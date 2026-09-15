import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// The outcome of trying to upload one batch.
///
/// The three cases are distinct on purpose: the ingress deliberately keeps *recoverable* failures
/// non-2xx (a 401/403 during a key rotation, a transient 400) so we retry them, and ACKs
/// permanently-invalid batches with 200 so we delete them. A `rejected` batch is one the server had a
/// verdict on; an `unreachable` one never got a verdict at all. Counting `unreachable` toward the
/// drop budget would turn any long offline stretch into data loss — the opposite of offline-first.
enum SendResult {
    /// 2xx — the backend took it; delete the local copy.
    case accepted
    /// Non-2xx with a response — retryable, and counts toward the head-batch drop budget.
    case rejected
    /// No response (offline, DNS failure, timeout) — retry forever; never counts.
    case unreachable
}

/// The transport seam the dispatcher talks to. Substitutable so the engine can be unit-tested without
/// a network (see the test target's fake). Port of `KTransport.kt` (Android).
protocol KTransport {
    func sendBatch(_ batch: KBatch, testUser: String?) -> SendResult
    func getCustomEventIds(_ ceVersion: UInt32) -> KNetwork.CustomEventLookup
    func registerCustomEvents(version: UInt32, eventCount: Int, gzipData: [UInt8]) -> Bool
}

/// HTTP transport for batches and custom-event registration, including the exact set of `K-*` headers
/// the Keewano backend ingress expects. Uses `URLSession` to keep the SDK dependency-free.
///
/// Owns everything URL/credential related: it derives the ingress and custom-event endpoints from the
/// `baseEndpoint` and holds the `appSecret` and optional `proxyAuthBearer`. All requests are built
/// through `open`, the single place that applies the headers common to every request (`K-SDK`, the
/// `K-Token` app secret, and — for test environments behind an authenticating proxy —
/// `Authorization: Bearer <proxyAuthBearer>`).
///
/// Requests are performed synchronously (via a semaphore) because the dispatcher calls this from its
/// own background thread. A malformed `baseEndpoint` yields nil endpoints, and every request then
/// resolves to `.unreachable`/no-op rather than trapping the host app.
final class KNetwork: KTransport {

    static let SDK_VERSION = "iOS/\(KeewanoVersion.string)"

    private static let CONNECT_TIMEOUT: TimeInterval = 15
    private static let READ_TIMEOUT: TimeInterval = 30

    private let ingressEndpoint: URL?
    private let ceRegEndpoint: URL?
    private let appSecret: String
    private let proxyAuthBearer: String?
    private let urlSession: URLSession

    init(baseEndpoint: String, appSecret: String, proxyAuthBearer: String?, urlSession: URLSession = .shared) {
        // Not force-unwrapped: a bad endpoint must disable uploads, not crash the host. The facade
        // also validates the endpoint before it gets here, so in practice these are always non-nil.
        self.ingressEndpoint = URL(string: "\(baseEndpoint)/in")
        self.ceRegEndpoint = URL(string: "\(baseEndpoint)/custom")
        self.appSecret = appSecret
        self.proxyAuthBearer = proxyAuthBearer
        self.urlSession = urlSession
    }

    /// Builds a request and applies the headers we want on every request: `K-SDK`, the `K-Token`
    /// app secret, and — when `proxyAuthBearer` is non-empty — `Authorization: Bearer …`.
    private func open(_ url: URL, _ method: String) -> URLRequest {
        var req = URLRequest(url: url)
        req.httpMethod = method
        req.timeoutInterval = Self.READ_TIMEOUT
        req.setValue(Self.SDK_VERSION, forHTTPHeaderField: "K-SDK")
        req.setValue(appSecret, forHTTPHeaderField: "K-Token")
        if let bearer = proxyAuthBearer, !bearer.isEmpty {
            req.setValue("Bearer \(bearer)", forHTTPHeaderField: "Authorization")
        }
        return req
    }

    /// Builds the batch upload request (headers + body), or nil if the ingress URL is invalid.
    /// Factored out so the header assembly — the ingress contract — is unit-testable without a live
    /// server.
    func buildBatchRequest(_ batch: KBatch, testUser: String?) -> URLRequest? {
        guard let ingressEndpoint = ingressEndpoint else { return nil }
        var req = open(ingressEndpoint, "POST")
        req.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        req.setValue(batch.installId.description, forHTTPHeaderField: "K-InstallId")
        req.setValue(batch.userId.description, forHTTPHeaderField: "K-Uid")
        req.setValue(batch.dataSessionId.description, forHTTPHeaderField: "K-DS")
        req.setValue(String(batch.batchNum), forHTTPHeaderField: "K-Batch")
        req.setValue(String(batch.batchStartTime), forHTTPHeaderField: "K-BatchStartTime")
        req.setValue(String(batch.batchEndTime), forHTTPHeaderField: "K-BatchEndTime")
        req.setValue(String(batch.batchVersion), forHTTPHeaderField: "K-BatchVersion")
        req.setValue(String(batch.customEventsVersion), forHTTPHeaderField: "K-CustomEventHash")
        if let testUser = testUser { req.setValue(testUser, forHTTPHeaderField: "K-Tester") }
        req.httpBody = batch.data.toData()
        return req
    }

    /// Sends a single batch. The event bytes go in the body; metadata travels in headers.
    func sendBatch(_ batch: KBatch, testUser: String?) -> SendResult {
        guard let req = buildBatchRequest(batch, testUser: testUser) else { return .unreachable }
        let code = performStatusCode(req)
        if code < 0 { return .unreachable }
        return (200...299).contains(code) ? .accepted : .rejected
    }

    /// Whether the backend already knows the custom-event mapping for `ceVersion`.
    final class CustomEventLookup {
        var hasMapping: Bool
        var needToRegister: Bool
        init(hasMapping: Bool, needToRegister: Bool) {
            self.hasMapping = hasMapping
            self.needToRegister = needToRegister
        }
    }

    func getCustomEventIds(_ ceVersion: UInt32) -> CustomEventLookup {
        guard let ceRegEndpoint = ceRegEndpoint else {
            return CustomEventLookup(hasMapping: false, needToRegister: false)
        }
        var req = open(ceRegEndpoint, "GET")
        req.setValue(String(ceVersion), forHTTPHeaderField: "K-CustomEventHash")
        switch performStatusCode(req) {
        case 200: return CustomEventLookup(hasMapping: true, needToRegister: false)
        case 204: return CustomEventLookup(hasMapping: false, needToRegister: true)
        default: return CustomEventLookup(hasMapping: false, needToRegister: false)
        }
    }

    /// Registers a custom-event definition set with the backend. `gzipData` is already gzip-compressed.
    func registerCustomEvents(version: UInt32, eventCount: Int, gzipData: [UInt8]) -> Bool {
        guard let ceRegEndpoint = ceRegEndpoint else { return false }
        var req = open(ceRegEndpoint, "POST")
        req.setValue(String(version), forHTTPHeaderField: "K-CustomEventHash")
        req.setValue(String(eventCount), forHTTPHeaderField: "K-CustomEventCount")
        req.setValue("gzip", forHTTPHeaderField: "Content-Encoding")
        req.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        // The payload is already gzipped (Content-Encoding: gzip), so write the bytes as-is.
        req.httpBody = Data(gzipData)
        let code = performStatusCode(req)
        return code == 200 || code == 201
    }

    // MARK: - Synchronous request execution

    /// Carries the status code out of the completion handler. See `performStatusCode`.
    /// `@unchecked Sendable`, and the "unchecked" is load-bearing: the semaphore in
    /// `performStatusCode` is what orders the completion handler's write before the read, and no
    /// compiler can see that. Do not add a second field or a second writer — the ordering argument
    /// covers exactly one write followed by one read.
    private final class StatusBox: @unchecked Sendable {
        var value = -1
    }

    /// Returns the HTTP status code, or -1 if there was no response (transport error / timeout).
    private func performStatusCode(_ request: URLRequest) -> Int {
        // A box rather than a captured `var`: the compiler cannot see that the semaphore
        // orders the completion handler's write before the read below, so a plain `var`
        // is a concurrency warning here (an error in Swift 6 mode). The semaphore is
        // still the synchronisation — this only gives the write somewhere legal to land.
        let status = StatusBox()
        let sem = DispatchSemaphore(value: 0)
        let task = urlSession.dataTask(with: request) { _, response, _ in
            if let http = response as? HTTPURLResponse { status.value = http.statusCode }
            sem.signal()
        }
        task.resume()
        if sem.wait(timeout: .now() + Self.CONNECT_TIMEOUT + Self.READ_TIMEOUT) == .timedOut {
            task.cancel()
            return -1
        }
        return status.value
    }
}
