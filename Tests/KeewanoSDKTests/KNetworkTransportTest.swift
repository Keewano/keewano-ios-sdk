import XCTest
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
@testable import KeewanoSDK

/// A stub transport layer, installed into a private `URLSession` so these tests never touch a network.
///
/// `KNetwork` takes its session by injection precisely so this is possible.
private final class StubURLProtocol: URLProtocol {

    /// What the next request should do: return `statusCode`, or fail outright when it is nil.
    nonisolated(unsafe) static var statusCode: Int? = 200
    nonisolated(unsafe) static var requestCount = 0

    static func reset(statusCode: Int?) {
        self.statusCode = statusCode
        requestCount = 0
    }

    override static func canInit(with request: URLRequest) -> Bool { true }
    override static func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        StubURLProtocol.requestCount += 1
        guard let url = request.url, let code = StubURLProtocol.statusCode else {
            // No status code configured: behave like an offline device — a transport error, no response.
            client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
            return
        }
        let response = HTTPURLResponse(url: url, statusCode: code, httpVersion: "HTTP/1.1", headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

/// Tests the status-code -> outcome mapping in `KNetwork`.
///
/// This is the delete-or-retry decision for every batch, and getting it wrong is silent: treating a
/// refusal as success deletes events the backend never stored, and treating an outage as a refusal
/// spends the head-batch drop budget so a long offline stretch turns into data loss.
final class KNetworkTransportTest: XCTestCase {

    private func makeNetwork() -> KNetwork {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubURLProtocol.self]
        return KNetwork(
            baseEndpoint: "https://ingress.example.test/data",
            appSecret: "token",
            proxyAuthBearer: nil,
            urlSession: URLSession(configuration: config)
        )
    }

    private func batch() -> KBatch {
        let b = KBatch(installId: KGuid.newGuid(), userId: KGuid.newGuid(), dataSessionId: KGuid.newGuid())
        b.data.writeString("event")
        return b
    }

    // MARK: - sendBatch

    /// Any 2xx means the backend took it — including the 200 it deliberately returns for a
    /// permanently-invalid batch, so we stop retrying something it will never accept.
    func testEvery2xxIsAccepted() {
        for code in [200, 201, 202, 204, 299] {
            StubURLProtocol.reset(statusCode: code)
            XCTAssertEqual(.accepted, makeNetwork().sendBatch(batch(), testUser: nil), "status \(code)")
        }
    }

    /// Non-2xx *with* a response is a refusal: retryable, and it counts toward the drop budget.
    func testNon2xxIsRejectedNotAnOutage() {
        for code in [400, 401, 403, 404, 429, 500, 503] {
            StubURLProtocol.reset(statusCode: code)
            XCTAssertEqual(.rejected, makeNetwork().sendBatch(batch(), testUser: nil), "status \(code)")
        }
    }

    /// No response at all must be `unreachable`, never `rejected` — otherwise being offline would
    /// burn the retry budget and drop events that were never actually refused.
    func testNoResponseIsUnreachable() {
        StubURLProtocol.reset(statusCode: nil)
        XCTAssertEqual(.unreachable, makeNetwork().sendBatch(batch(), testUser: nil))
    }

    // MARK: - Custom-event mapping lookup

    func testLookup200MeansTheBackendAlreadyHasTheMapping() {
        StubURLProtocol.reset(statusCode: 200)
        let lookup = makeNetwork().getCustomEventIds(42)
        XCTAssertTrue(lookup.hasMapping)
        XCTAssertFalse(lookup.needToRegister)
    }

    func testLookup204AsksTheCallerToRegister() {
        StubURLProtocol.reset(statusCode: 204)
        let lookup = makeNetwork().getCustomEventIds(42)
        XCTAssertFalse(lookup.hasMapping)
        XCTAssertTrue(lookup.needToRegister)
    }

    /// Anything else — including 202 "accepted but not yet usable" — means neither usable nor ready
    /// to register, so the batch waits on disk rather than uploading against a mapping the backend
    /// cannot resolve.
    func testAnyOtherLookupStatusMeansNeitherUsableNorRegisterable() {
        for code in [202, 400, 500] {
            StubURLProtocol.reset(statusCode: code)
            let lookup = makeNetwork().getCustomEventIds(42)
            XCTAssertFalse(lookup.hasMapping, "status \(code)")
            XCTAssertFalse(lookup.needToRegister, "status \(code)")
        }
    }

    // MARK: - Custom-event registration

    func testRegistrationSucceedsOnlyOn200Or201() {
        for code in [200, 201] {
            StubURLProtocol.reset(statusCode: code)
            XCTAssertTrue(
                makeNetwork().registerCustomEvents(version: 7, eventCount: 3, gzipData: [1, 2, 3]),
                "status \(code)")
        }
        for code in [202, 204, 400, 500] {
            StubURLProtocol.reset(statusCode: code)
            XCTAssertFalse(
                makeNetwork().registerCustomEvents(version: 7, eventCount: 3, gzipData: [1, 2, 3]),
                "status \(code)")
        }
    }

    func testRegistrationFailureIsReportedWhenThereIsNoResponse() {
        StubURLProtocol.reset(statusCode: nil)
        XCTAssertFalse(makeNetwork().registerCustomEvents(version: 7, eventCount: 3, gzipData: [1, 2, 3]))
    }

    /// An endpoint string `URL(string:)` cannot parse at all disables uploads rather than crashing,
    /// and must not even attempt a request.
    ///
    /// Note this only covers genuinely unparseable strings. `URL(string:)` is lenient — an empty base
    /// yields the *relative* URL "/in", which is non-nil and slips past this check. Nothing reaches
    /// `KNetwork` that way in practice because `KeewanoConfig.normalizeEndpoint` requires https and a
    /// host first; that, not this guard, is what actually keeps a junk endpoint out.
    func testAnUnparseableEndpointReportsUnreachableWithoutSendingAnything() {
        StubURLProtocol.reset(statusCode: 200)
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubURLProtocol.self]
        let net = KNetwork(
            baseEndpoint: "https://bad host.example", appSecret: "token",
            proxyAuthBearer: nil, urlSession: URLSession(configuration: config))

        XCTAssertEqual(.unreachable, net.sendBatch(batch(), testUser: nil))
        XCTAssertEqual(0, StubURLProtocol.requestCount)
    }
}
