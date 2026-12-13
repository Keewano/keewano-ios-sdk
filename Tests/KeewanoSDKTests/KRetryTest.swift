import XCTest
@testable import KeewanoSDK

/// Upload-cycle behaviour: retry the head batch, drop it after a bounded number of *refusals* (never
/// on mere unreachability), and honour a denied-consent purge. Drives the send path synchronously via
/// `_testLoadAndSendOnce` (the dispatcher is created with `startSendThread: false`) so the assertions
/// don't race the background thread or wait out its 30 s idle backoff.
final class KRetryTest: XCTestCase {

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
    private func seedOneBatch(endTime: UInt32 = 1000, num: Int32 = 0) {
        let b = KBatch(installId: KGuid.fromUInt64(1), userId: KGuid.fromUInt64(2), dataSessionId: KGuid.fromUInt64(3))
        b.batchNum = num
        b.batchStartTime = endTime
        b.batchEndTime = endTime
        b.data.writeUInt32(UInt32(endTime))
        b.data.writeUInt16(KEvents.BUTTON_CLICK)
        b.data.writeString(String(repeating: "x", count: 40))
        _ = KSerializer.saveToFile(b, "\(workDir!)/\(endTime)_\(num)_\(KGuid.fromUInt64(1).wireHex).kwub")
    }

    private func makeDispatcher(_ transport: FakeTransport, consent: UserConsentState = .notRequired)
        -> KEventDispatcher
    {
        KEventDispatcher(
            workingDirectory: workDir,
            endpoint: "https://example.test",
            appSecret: "token",
            initialConsent: consent,
            installId: KGuid.fromUInt64(1),
            initialUserId: KGuid.empty,
            dataSessionId: KGuid.fromUInt64(3),
            now: { 1000 },
            network: transport,
            startSendThread: false
        )
    }

    /// The first event id in a loaded batch's data stream (uint32 timestamp, then the uint16 id).
    private func firstEventId(inFileAt path: String) -> UInt16 {
        let loaded = KBatch(installId: KGuid.empty, userId: KGuid.empty, dataSessionId: KGuid.empty)
        XCTAssertGreaterThanOrEqual(KSerializer.loadFromFile(path, loaded), 0)
        let bytes = loaded.data.toByteArray()
        return UInt16(bytes[4]) | (UInt16(bytes[5]) << 8)
    }

    func testRejectedHeadBatchIsDroppedAfterMaxAttempts() {
        seedOneBatch()
        let fake = FakeTransport(result: .rejected)
        let d = makeDispatcher(fake)
        defer { d.stop() }

        XCTAssertEqual(1, d._testPendingCount())
        for _ in 0..<KEventDispatcher.MAX_BATCH_ATTEMPTS {
            XCTAssertFalse(d._testLoadAndSendOnce())  // each cycle ends on a refusal
        }

        XCTAssertEqual(KEventDispatcher.MAX_BATCH_ATTEMPTS, fake.sendCount)
        XCTAssertEqual(1, d._testPendingCount())  // the marker keeps the slot rather than vanishing
        XCTAssertEqual(
            KEvents.BATCH_DROPPED, firstEventId(inFileAt: "\(workDir!)/1000_0_\(KGuid.fromUInt64(1).wireHex).kwub"))
    }

    func testUnreachableNeverCountsTowardDrop() {
        seedOneBatch()
        let fake = FakeTransport(result: .unreachable)
        let d = makeDispatcher(fake)
        defer { d.stop() }

        for _ in 0..<(KEventDispatcher.MAX_BATCH_ATTEMPTS * 2) {
            XCTAssertFalse(d._testLoadAndSendOnce())
        }

        XCTAssertEqual(KEventDispatcher.MAX_BATCH_ATTEMPTS * 2, fake.sendCount)
        XCTAssertEqual(1, d._testPendingCount())
        // Still the original event — an offline stretch must never turn into data loss.
        XCTAssertEqual(
            KEvents.BUTTON_CLICK, firstEventId(inFileAt: "\(workDir!)/1000_0_\(KGuid.fromUInt64(1).wireHex).kwub"))
    }

    func testAcceptedBatchIsDeletedAndQueueDrains() {
        seedOneBatch()
        let fake = FakeTransport(result: .accepted)
        let d = makeDispatcher(fake)
        defer { d.stop() }

        XCTAssertTrue(d._testLoadAndSendOnce())
        XCTAssertEqual(1, fake.sendCount)
        XCTAssertEqual(0, d._testPendingCount())
    }

    func testDeniedConsentPurgesQueueWithoutSending() {
        seedOneBatch()
        let fake = FakeTransport(result: .accepted)
        let d = makeDispatcher(fake, consent: .denied)
        defer { d.stop() }

        XCTAssertTrue(d._testLoadAndSendOnce())  // denied → nothing to retry
        XCTAssertEqual(0, fake.sendCount)  // nothing was uploaded
        XCTAssertEqual(0, d._testPendingCount())  // and the on-disk queue was purged
    }
}
