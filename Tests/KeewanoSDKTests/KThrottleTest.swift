import XCTest
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
@testable import KeewanoSDK

/// A clock the test moves by hand, so a throttle can be held on or ended without waiting it out.
private final class FakeClock: @unchecked Sendable {
    var nanos: Int64 = 0
}

/// An ingress that answers 429 with `Retry-After: 2` until told otherwise, and records what reached it.
private final class ThrottlingIngress: URLProtocol {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var _status = 429
    nonisolated(unsafe) private static var _received: [(batchNum: Int, at: Date)] = []

    static var status: Int {
        get { lock.lock(); defer { lock.unlock() }; return _status }
        set { lock.lock(); _status = newValue; lock.unlock() }
    }

    static var received: [(batchNum: Int, at: Date)] {
        lock.lock(); defer { lock.unlock() }
        return _received
    }

    static func reset() {
        lock.lock(); _status = 429; _received = []; lock.unlock()
    }

    override static func canInit(with request: URLRequest) -> Bool { true }
    override static func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let batchNum = Int(request.value(forHTTPHeaderField: "K-Batch") ?? "") ?? -1
        Self.lock.lock()
        Self._received.append((batchNum, Date()))
        let status = Self._status
        Self.lock.unlock()

        // 2 s rather than 1, so the checks below can't overlap the end of the throttle on a slow runner.
        let headers = status == 429 ? ["Retry-After": "2"] : nil
        let response = HTTPURLResponse(
            url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

/// 429/503 handling: the `Retry-After` wait, the upload hold it causes, and that it never drops data.
final class KThrottleTest: XCTestCase {

    private var workDir: String!

    override func setUpWithError() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        workDir = url.path
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(atPath: workDir)
    }

    /// Writes one `.kwub` batch to disk containing a single BUTTON_CLICK event.
    private func seedBatch(endTime: UInt32, num: Int32, customEventsVersion: UInt32 = 0) {
        let b = KBatch(installId: KGuid.fromUInt64(1), userId: KGuid.fromUInt64(2), dataSessionId: KGuid.fromUInt64(3))
        b.batchNum = num
        b.customEventsVersion = customEventsVersion
        b.batchStartTime = endTime
        b.batchEndTime = endTime
        b.data.writeUInt32(UInt32(endTime))
        b.data.writeUInt16(KEvents.BUTTON_CLICK)
        b.data.writeString(String(repeating: "x", count: 40))
        _ = KSerializer.saveToFile(b, batchPath(endTime: endTime, num: num))
    }

    /// Where the dispatcher keeps a batch collected under install id 1: `<endTime>_<num>_<installIdHex>.kwub`.
    private func batchPath(endTime: UInt32, num: Int32) -> String {
        "\(workDir!)/\(endTime)_\(num)_\(KGuid.fromUInt64(1).wireHex).kwub"
    }

    private func makeDispatcher(
        _ network: KTransport, clock: FakeClock? = nil, customEventSet: CustomEventSet? = nil,
        startSendThread: Bool = false
    ) -> KEventDispatcher {
        KEventDispatcher(
            workingDirectory: workDir,
            endpoint: "https://example.test",
            appSecret: "token",
            initialConsent: .notRequired,
            installId: KGuid.fromUInt64(1),
            initialUserId: KGuid.empty,
            dataSessionId: KGuid.fromUInt64(3),
            customEventSet: customEventSet,
            now: { 1000 },
            network: network,
            nanoClock: clock.map { c in { c.nanos } } ?? { Int64(DispatchTime.now().uptimeNanoseconds) },
            startSendThread: startSendThread
        )
    }

    /// The first event id in a batch file's data stream (uint32 timestamp, then the uint16 id).
    private func firstEventId(inFileAt path: String) -> UInt16 {
        let loaded = KBatch(installId: KGuid.empty, userId: KGuid.empty, dataSessionId: KGuid.empty)
        XCTAssertGreaterThanOrEqual(KSerializer.loadFromFile(path, loaded), 0)
        let bytes = loaded.data.toByteArray()
        return UInt16(bytes[4]) | (UInt16(bytes[5]) << 8)
    }

    private func batchFileCount() -> Int {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: workDir)) ?? []
        return names.filter { $0.hasSuffix(".kwub") }.count
    }

    private func awaitUntil(_ what: String, timeout: TimeInterval = 10, _ condition: () -> Bool) {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline && !condition() { usleep(10_000) }
        XCTAssertTrue(condition(), "timed out waiting for \(what)")
    }

    // MARK: - Retry-After

    func testRetryAfterIsClampedDeltaSeconds() {
        let cases: [(String, Int64)] = [
            ("5", 5_000), ("0005", 5_000), (" 7 ", 7_000), ("0", 1_000), ("1", 1_000),
            ("300", 300_000), ("301", 300_000), ("99999999999999999999", 300_000),
            (String(repeating: "9", count: 5000), 300_000),
        ]
        for (header, expected) in cases {
            XCTAssertEqual(expected, KNetwork.computeThrottleWaitMs(header, jitter: 0), "header '\(header.prefix(20))'")
        }
    }

    func testUnusableRetryAfterGivesNoWait() {
        // "\u{00B2}" is superscript two and "\u{0665}" Arabic-Indic five: digits, but not ASCII ones.
        let headers: [String?] = [
            nil, "", "   ", "-1", "+5", "5.0", "abc", "\u{00B2}", "\u{0665}", "Wed, 21 Oct 2015 07:28:00 GMT",
        ]
        for header in headers {
            XCTAssertNil(KNetwork.computeThrottleWaitMs(header, jitter: 0), "header '\(header ?? "nil")'")
        }
    }

    func testJitterStretchesTheWaitByUpToTwentyPercent() {
        XCTAssertEqual(12_000, KNetwork.computeThrottleWaitMs("10", jitter: KNetwork.RETRY_AFTER_JITTER))
    }

    func testJitterSpreadsRetriesAcrossClients() {
        let waits = (0..<1000).map { _ in KNetwork.computeThrottleWaitMs("10")! }
        XCTAssertGreaterThanOrEqual(waits.min()!, 10_000)
        XCTAssertLessThan(waits.max()!, 12_000)
        XCTAssertGreaterThan(Set(waits).count, 500)
        XCTAssertGreaterThan(waits.max()! - waits.min()!, 1_500)
    }

    func testTheThrottleWaitRoundsUpAndNeverExceedsTheIdleWait() {
        // 0.4 ms left must not round to 0, which waitOne reads as "no timeout".
        XCTAssertEqual(1, KEventDispatcher.throttleWaitMillis(400_000))
        XCTAssertEqual(5_000, KEventDispatcher.throttleWaitMillis(5_000_000_000))
        // The longest throttle, 300 s plus 20 % jitter, still wakes on the 30 s idle cadence.
        XCTAssertEqual(30_000, KEventDispatcher.throttleWaitMillis(360_000_000_000))
    }

    // MARK: - Dispatcher

    func testAThrottledBatchNeverSpendsTheAttemptBudget() {
        seedBatch(endTime: 1000, num: 0)
        let clock = FakeClock()
        let fake = FakeTransport(result: .throttled(throttleWaitMs: 5_000))
        let d = makeDispatcher(fake, clock: clock)
        defer { d.stop() }

        for _ in 0..<(KEventDispatcher.MAX_BATCH_ATTEMPTS * 3) {
            XCTAssertFalse(d._testLoadAndSendOnce())
            clock.nanos += 5_000_000_000
        }

        XCTAssertEqual(KEventDispatcher.MAX_BATCH_ATTEMPTS * 3, fake.sendCount)
        XCTAssertEqual(1, d._testPendingCount())
        XCTAssertEqual(KEvents.BUTTON_CLICK, firstEventId(inFileAt: batchPath(endTime: 1000, num: 0)))
    }

    func testAThrottleHoldsEveryUploadUntilRetryAfterHasPassed() {
        seedBatch(endTime: 1000, num: 0)
        let clock = FakeClock()
        let fake = FakeTransport(result: .throttled(throttleWaitMs: 5_000))
        let d = makeDispatcher(fake, clock: clock)
        defer { d.stop() }

        XCTAssertFalse(d._testLoadAndSendOnce())
        clock.nanos = 4_999_999_999
        // Skipped, not failed: the loop must not fall back to the idle wait once the throttle ends.
        XCTAssertTrue(d._testLoadAndSendOnce())
        XCTAssertEqual(1, fake.sendCount, "nothing may be sent before Retry-After has passed")

        fake.result = .accepted
        clock.nanos = 5_000_000_000
        XCTAssertTrue(d._testLoadAndSendOnce())
        XCTAssertEqual(2, fake.sendCount)
        XCTAssertEqual(0, d._testPendingCount())
    }

    func testAThrottleWithoutRetryAfterHoldsUploadsForTheIdleWait() {
        seedBatch(endTime: 1000, num: 0)
        let clock = FakeClock()
        let fake = FakeTransport(result: .throttled(throttleWaitMs: nil))
        let d = makeDispatcher(fake, clock: clock)
        defer { d.stop() }

        XCTAssertFalse(d._testLoadAndSendOnce())
        clock.nanos = 29_999_999_999
        XCTAssertTrue(d._testLoadAndSendOnce())
        XCTAssertEqual(1, fake.sendCount, "nothing may be sent within the 30 s idle wait")

        clock.nanos = 30_000_000_000
        XCTAssertFalse(d._testLoadAndSendOnce())
        XCTAssertEqual(2, fake.sendCount)
    }

    /// A failure right after the head batch was accepted lands on a new head, so its attempt count must
    /// start fresh whatever the failure; otherwise one refusal of the new head would drop it.
    func testAFailureAfterASettledBatchStartsTheNewHeadsCountFresh() {
        seedBatch(endTime: 1000, num: 0)
        seedBatch(endTime: 1001, num: 1)
        let clock = FakeClock()
        let fake = FakeTransport(result: .unreachable)
        fake.script = Array(repeating: .rejected, count: KEventDispatcher.MAX_BATCH_ATTEMPTS - 1)  // batch 0
        fake.script += [.accepted, .throttled(throttleWaitMs: nil)]  // batch 0, then batch 1 in one cycle
        fake.script += [.rejected]  // batch 1
        let d = makeDispatcher(fake, clock: clock)
        defer { d.stop() }

        for _ in 0..<KEventDispatcher.MAX_BATCH_ATTEMPTS {
            XCTAssertFalse(d._testLoadAndSendOnce())
        }
        clock.nanos += 30_000_000_000
        XCTAssertFalse(d._testLoadAndSendOnce())

        XCTAssertTrue(fake.script.isEmpty)
        XCTAssertEqual(
            KEvents.BUTTON_CLICK, firstEventId(inFileAt: batchPath(endTime: 1001, num: 1)),
            "one refusal must not drop the new head")
    }

    // MARK: - Custom-event registration

    /// A dispatcher whose seeded batch carries custom-event version 7, so its upload goes through the lookup.
    private func makeCustomEventDispatcher(_ fake: FakeTransport, clock: FakeClock) -> KEventDispatcher {
        seedBatch(endTime: 1000, num: 0, customEventsVersion: 7)
        return makeDispatcher(
            fake, clock: clock, customEventSet: CustomEventSet(version: 7, eventCount: 1, gzipData: [1, 2, 3]))
    }

    func testAThrottledLookupHoldsUploadsUntilRetryAfterWithoutReprobing() {
        let clock = FakeClock()
        let fake = FakeTransport(result: .accepted)
        fake.lookupResult = KNetwork.CustomEventLookup(
            hasMapping: false, needToRegister: false, isThrottled: true, throttleWaitMs: 5_000)
        let d = makeCustomEventDispatcher(fake, clock: clock)
        defer { d.stop() }

        XCTAssertFalse(d._testLoadAndSendOnce())
        clock.nanos = 4_999_999_999
        XCTAssertTrue(d._testLoadAndSendOnce())
        XCTAssertEqual(1, fake.lookupCount, "a wake-up during the throttle must not re-probe")
        XCTAssertEqual(0, fake.sendCount)

        fake.lookupResult = KNetwork.CustomEventLookup(hasMapping: true, needToRegister: false)
        clock.nanos = 5_000_000_000
        XCTAssertTrue(d._testLoadAndSendOnce())
        XCTAssertEqual(2, fake.lookupCount)
        XCTAssertEqual(1, fake.sendCount)
        XCTAssertEqual(0, d._testPendingCount())
    }

    func testAThrottledRegistrationHoldsUploadsUntilRetryAfter() {
        let clock = FakeClock()
        let fake = FakeTransport(result: .accepted)
        fake.lookupResult = KNetwork.CustomEventLookup(hasMapping: false, needToRegister: true)
        fake.registerResult = .throttled(throttleWaitMs: 5_000)
        let d = makeCustomEventDispatcher(fake, clock: clock)
        defer { d.stop() }

        XCTAssertFalse(d._testLoadAndSendOnce())
        clock.nanos = 4_999_999_999
        XCTAssertTrue(d._testLoadAndSendOnce())
        XCTAssertEqual(1, fake.lookupCount, "a wake-up during the throttle must not re-probe")
        XCTAssertEqual(1, fake.registerCount)
        XCTAssertEqual(0, fake.sendCount)

        fake.registerResult = .accepted
        clock.nanos = 5_000_000_000
        XCTAssertTrue(d._testLoadAndSendOnce())
        XCTAssertEqual(2, fake.registerCount)
        XCTAssertEqual(1, fake.sendCount)
        XCTAssertEqual(0, d._testPendingCount())
    }

    /// A refused registration is not a throttle: the next cycle retries it at once, and it never drops the batch.
    func testARefusedRegistrationNeitherHoldsUploadsNorSpendsTheAttemptBudget() {
        let clock = FakeClock()
        let fake = FakeTransport(result: .accepted)
        fake.lookupResult = KNetwork.CustomEventLookup(hasMapping: false, needToRegister: true)
        fake.registerResult = .rejected
        let d = makeCustomEventDispatcher(fake, clock: clock)
        defer { d.stop() }

        for _ in 0..<(KEventDispatcher.MAX_BATCH_ATTEMPTS + 1) {
            XCTAssertFalse(d._testLoadAndSendOnce())
        }

        XCTAssertEqual(KEventDispatcher.MAX_BATCH_ATTEMPTS + 1, fake.registerCount)
        XCTAssertEqual(0, fake.sendCount)
        XCTAssertEqual(KEvents.BUTTON_CLICK, firstEventId(inFileAt: batchPath(endTime: 1000, num: 0)))
    }

    /// End to end through the real `KNetwork` and send thread: new events reach disk during the
    /// throttle, nothing reaches the ingress before `Retry-After`, then every held batch arrives in order.
    func testAThrottledIngressReceivesNothingUntilRetryAfterThenEveryHeldBatchInOrder() {
        ThrottlingIngress.reset()
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [ThrottlingIngress.self]
        let network = KNetwork(
            baseEndpoint: "https://ingress.example.test/data", appSecret: "token", proxyAuthBearer: nil,
            urlSession: URLSession(configuration: config))
        let d = makeDispatcher(network, startSendThread: true)
        defer { d.stop() }

        d.addEvent(KEvents.BUTTON_CLICK, "first")
        d.persistNow()
        awaitUntil("the first upload") { ThrottlingIngress.received.count == 1 }

        // One signal can carry several events, so each one waits for its batch to reach disk.
        for files in 2...3 {
            d.addEvent(KEvents.BUTTON_CLICK, "during-throttle")
            d.sendNow()
            awaitUntil("event \(files) to reach disk") { batchFileCount() == files }
        }
        usleep(300_000)
        XCTAssertEqual(1, ThrottlingIngress.received.count, "nothing may be sent before Retry-After has passed")

        ThrottlingIngress.status = 200
        awaitUntil("the held batches to drain once the throttle ends") { batchFileCount() == 0 }

        let received = ThrottlingIngress.received
        XCTAssertEqual([0, 0, 1, 2], received.map { $0.batchNum })
        XCTAssertGreaterThanOrEqual(received[1].at.timeIntervalSince(received[0].at), 2.0)
    }
}
