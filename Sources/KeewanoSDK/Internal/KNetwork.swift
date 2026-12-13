import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// The outcome of trying to upload one batch.
///
/// The cases are distinct on purpose: the ingress deliberately keeps *recoverable* failures
/// non-2xx (a 401/403 during a key rotation, a transient 400) so we retry them, and ACKs
/// permanently-invalid batches with 200 so we delete them. A `rejected` batch is one the server had a
/// verdict on; an `unreachable` one never got a verdict at all. Counting `unreachable` toward the
/// drop budget would turn any long offline stretch into data loss — the opposite of offline-first.
enum SendResult: Equatable {
    /// 2xx — the backend took it; delete the local copy.
    case accepted
    /// Non-2xx other than 429/503 with a response — retryable, and counts toward the head-batch drop budget.
    case rejected
    /// No response (offline, DNS failure, timeout) — retry forever; never counts.
    case unreachable
    /// 429 or 503 — the batch is fine, but nothing should be sent for `throttleWaitMs` (from
    /// `Retry-After`, nil when it carried no usable one). Never counts toward the drop budget.
    case throttled(throttleWaitMs: Int64?)
}

/// The transport seam the dispatcher talks to. Substitutable so the engine can be unit-tested without
/// a network (see the test target's fake). Port of `KTransport.kt` (Android).
protocol KTransport {
    func sendBatch(_ batch: KBatch, testUser: String?) -> SendResult
    func getCustomEventIds(_ ceVersion: UInt32) -> KNetwork.CustomEventLookup
    func registerCustomEvents(version: UInt32, eventCount: Int, gzipData: [UInt8]) -> SendResult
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

    /// Statuses that mean "slow down": the gateway answers its rate limits with 429, and the ingress
    /// sheds load with 503. Retrying them is always right, so they never count toward the drop budget.
    private static let THROTTLE_STATUS: Set<Int> = [429, 503]

    /// Floor of an honored `Retry-After`, so a `0` cannot turn into a tight retry loop.
    static let MIN_RETRY_AFTER_MS: Int64 = 1_000

    /// Ceiling of an honored `Retry-After`, so one wrong or hostile header cannot stop uploads for hours.
    static let MAX_RETRY_AFTER_MS: Int64 = 300_000

    /// Each wait is stretched by a random 0-20 %, so throttled clients don't all retry on the same second.
    static let RETRY_AFTER_JITTER = 0.2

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
        let reply = performRequest(req)
        if reply.statusCode < 0 { return .unreachable }
        if (200...299).contains(reply.statusCode) { return .accepted }
        if Self.THROTTLE_STATUS.contains(reply.statusCode) {
            KLog.debug("Ingress throttled batch \(batch.batchNum) with status \(reply.statusCode).")
            return .throttled(throttleWaitMs: Self.computeThrottleWaitMs(reply.retryAfter))
        }
        return .rejected
    }

    /// Returns how long to hold uploads after a throttled response, from its `Retry-After` `header`:
    /// delta-seconds clamped to `MIN_RETRY_AFTER_MS`...`MAX_RETRY_AFTER_MS`, stretched by `jitter`
    /// (0 to `RETRY_AFTER_JITTER`). Returns nil for a missing header, an HTTP-date, or anything else
    /// that is not a non-negative integer; the caller then uses its own back-off. Never traps.
    static func computeThrottleWaitMs(
        _ header: String?,
        jitter: Double = Double.random(in: 0..<RETRY_AFTER_JITTER)
    ) -> Int64? {
        guard let digits = header?.trimmingCharacters(in: .whitespaces), !digits.isEmpty else { return nil }
        let maxSeconds = MAX_RETRY_AFTER_MS / 1_000
        var seconds: Int64 = 0
        for byte in digits.utf8 {
            // ASCII only: Character.isNumber accepts other scripts' digits.
            guard (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(byte) else { return nil }
            // Capping every step keeps any length from overflowing, and leading zeros stay harmless.
            seconds = min(seconds * 10 + Int64(byte - UInt8(ascii: "0")), maxSeconds)
        }
        let waitMs = max(seconds * 1_000, MIN_RETRY_AFTER_MS)
        return Int64(Double(waitMs) * (1 + jitter))
    }

    /// Whether the backend already knows the custom-event mapping for `ceVersion`. `isThrottled` means a
    /// 429/503, whose `throttleWaitMs` is computed as for a throttled batch.
    final class CustomEventLookup {
        var hasMapping: Bool
        var needToRegister: Bool
        var isThrottled: Bool
        var throttleWaitMs: Int64?
        init(hasMapping: Bool, needToRegister: Bool, isThrottled: Bool = false, throttleWaitMs: Int64? = nil) {
            self.hasMapping = hasMapping
            self.needToRegister = needToRegister
            self.isThrottled = isThrottled
            self.throttleWaitMs = throttleWaitMs
        }
    }

    func getCustomEventIds(_ ceVersion: UInt32) -> CustomEventLookup {
        guard let ceRegEndpoint = ceRegEndpoint else {
            return CustomEventLookup(hasMapping: false, needToRegister: false)
        }
        var req = open(ceRegEndpoint, "GET")
        req.setValue(String(ceVersion), forHTTPHeaderField: "K-CustomEventHash")
        let reply = performRequest(req)
        switch reply.statusCode {
        case 200: return CustomEventLookup(hasMapping: true, needToRegister: false)
        case 204: return CustomEventLookup(hasMapping: false, needToRegister: true)
        case let code where Self.THROTTLE_STATUS.contains(code):
            KLog.debug("Ingress throttled the custom-event lookup with status \(code).")
            return CustomEventLookup(
                hasMapping: false, needToRegister: false, isThrottled: true,
                throttleWaitMs: Self.computeThrottleWaitMs(reply.retryAfter))
        default: return CustomEventLookup(hasMapping: false, needToRegister: false)
        }
    }

    /// Registers a custom-event definition set with the backend. `gzipData` is already gzip-compressed.
    /// Returns `.accepted` on 200/201 and `.throttled` on 429/503; any other status is `.rejected`.
    func registerCustomEvents(version: UInt32, eventCount: Int, gzipData: [UInt8]) -> SendResult {
        guard let ceRegEndpoint = ceRegEndpoint else { return .unreachable }
        var req = open(ceRegEndpoint, "POST")
        req.setValue(String(version), forHTTPHeaderField: "K-CustomEventHash")
        req.setValue(String(eventCount), forHTTPHeaderField: "K-CustomEventCount")
        req.setValue("gzip", forHTTPHeaderField: "Content-Encoding")
        req.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        // The payload is already gzipped (Content-Encoding: gzip), so write the bytes as-is.
        req.httpBody = Data(gzipData)
        let reply = performRequest(req)
        if reply.statusCode < 0 { return .unreachable }
        if reply.statusCode == 200 || reply.statusCode == 201 { return .accepted }
        if Self.THROTTLE_STATUS.contains(reply.statusCode) {
            KLog.debug("Ingress throttled the custom-event registration with status \(reply.statusCode).")
            return .throttled(throttleWaitMs: Self.computeThrottleWaitMs(reply.retryAfter))
        }
        return .rejected
    }

    // MARK: - Synchronous request execution

    /// What a request got back: the HTTP status code (-1 for no response) and its `Retry-After` header.
    private struct Reply {
        var statusCode = -1
        var retryAfter: String?
    }

    /// Carries the reply out of the completion handler. See `performRequest`.
    /// `@unchecked Sendable`, and the "unchecked" is load-bearing: the semaphore in
    /// `performRequest` is what orders the completion handler's write before the read, and no
    /// compiler can see that. Do not add a second field or a second writer — the ordering argument
    /// covers exactly one write followed by one read.
    private final class StatusBox: @unchecked Sendable {
        var value = Reply()
    }

    private func performRequest(_ request: URLRequest) -> Reply {
        // A box rather than a captured `var`: the compiler cannot see that the semaphore
        // orders the completion handler's write before the read below, so a plain `var`
        // is a concurrency warning here (an error in Swift 6 mode). The semaphore is
        // still the synchronisation — this only gives the write somewhere legal to land.
        let status = StatusBox()
        let sem = DispatchSemaphore(value: 0)
        let task = urlSession.dataTask(with: request) { _, response, _ in
            if let http = response as? HTTPURLResponse {
                status.value = Reply(
                    statusCode: http.statusCode, retryAfter: http.value(forHTTPHeaderField: "Retry-After"))
            }
            sem.signal()
        }
        task.resume()
        if sem.wait(timeout: .now() + Self.CONNECT_TIMEOUT + Self.READ_TIMEOUT) == .timedOut {
            task.cancel()
            return Reply()
        }
        return status.value
    }
}
