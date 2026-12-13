import XCTest
@testable import KeewanoSDK

/// How the on-disk queue is recovered at start-up: continuing the batch numbering past files a
/// previous process left behind, and surviving whatever else is sitting in the work folder.
///
/// Drives everything synchronously (`startSendThread: false`) so the assertions don't race the send
/// thread or wait out its idle backoff.
final class KQueueRecoveryTest: XCTestCase {

    private var workDir: String!

    override func setUpWithError() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        workDir = url.path
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(atPath: workDir)
    }

    /// A fixed clock: every batch this dispatcher writes lands on the same `batchEndTime`, so the
    /// filename can only stay unique if `batchNum` keeps advancing. That is exactly the collision
    /// being guarded against.
    private func makeDispatcher(_ transport: FakeTransport = FakeTransport(result: .accepted)) -> KEventDispatcher {
        KEventDispatcher(
            workingDirectory: workDir,
            endpoint: "https://example.test",
            appSecret: "token",
            initialConsent: .notRequired,
            installId: KGuid.fromUInt64(1),
            initialUserId: KGuid.empty,
            dataSessionId: KGuid.fromUInt64(3),
            now: { 1000 },
            network: transport,
            startSendThread: false
        )
    }

    private func batchFiles() -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: workDir)) ?? [])
            .filter { $0.hasSuffix(".kwub") }
            .sorted()
    }

    /// A previous process left batches on disk; this one must not reuse their numbers.
    ///
    /// Batch files are named `<batchEndTime>_<batchNum>_<installIdHex>.kwub`. Restarting the counter at 0 each
    /// launch let a new batch land on an existing filename and silently overwrite it — a window that
    /// opens precisely during a crash loop, when the unsent file holds the crash being diagnosed.
    func testBatchNumbersContinuePastFilesLeftByAPreviousProcess() {
        let first = makeDispatcher()
        first.reportButtonClick("from-run-1")
        first.persistNow()
        let afterFirstRun = batchFiles()
        XCTAssertEqual(1, afterFirstRun.count)

        // A second dispatcher over the same folder, same clock — i.e. the next process launch.
        let second = makeDispatcher()
        second.reportButtonClick("from-run-2")
        second.persistNow()

        let afterSecondRun = batchFiles()
        XCTAssertEqual(2, afterSecondRun.count, "the second run overwrote the first run's batch")
        XCTAssertEqual(
            afterFirstRun[0], afterSecondRun.first { $0 == afterFirstRun[0] },
            "the original file should still be there, untouched")
        XCTAssertEqual(2, second._testPendingCount())
    }

    /// Numbering keeps advancing across several launches, not just the first two.
    func testNumberingKeepsAdvancingAcrossRepeatedLaunches() {
        for i in 0..<4 {
            let d = makeDispatcher()
            d.reportButtonClick("launch-\(i)")
            d.persistNow()
        }
        XCTAssertEqual(4, batchFiles().count)
        XCTAssertEqual(4, Set(batchFiles()).count, "filenames must be unique")
    }

    /// The work folder also holds non-batch files the SDK owns (`test_user.info`, `<version>.map.gz`),
    /// files older SDK versions left behind (`onboarding.counters`) and anything else that ends up
    /// there. None of it may be mistaken for a batch.
    func testNonBatchFilesInTheWorkFolderAreIgnored() throws {
        for junk in ["test_user.info", "onboarding.counters", "42.map.gz", "notes.txt", "1000_0.kwub.tmp"] {
            try Data("junk".utf8).write(to: URL(fileURLWithPath: "\(workDir!)/\(junk)"))
        }
        // A .kwub whose name doesn't parse as <endTime>_<num>_<installIdHex> must also be skipped.
        for name in ["not-a-batch-name.kwub", "1000_0_not-hex.kwub", "1000_0_1_2.kwub"] {
            try Data("junk".utf8).write(to: URL(fileURLWithPath: "\(workDir!)/\(name)"))
        }

        let d = makeDispatcher()
        XCTAssertEqual(0, d._testPendingCount(), "only well-named .kwub files count as batches")

        d.reportButtonClick("hello")
        d.persistNow()
        XCTAssertEqual(1, d._testPendingCount())
    }

    /// An unparseable batch file must not wedge the queue: the cycle deletes it and moves on, rather
    /// than retrying a file that can never be sent.
    func testAnUnparseableBatchFileIsDeletedAndTheQueueMovesPast() throws {
        // A correctly-named file whose contents are not a valid frame.
        try Data([0xDE, 0xAD, 0xBE, 0xEF]).write(
            to: URL(fileURLWithPath: "\(workDir!)/900_0_\(KGuid.fromUInt64(1).wireHex).kwub"))

        let transport = FakeTransport(result: .accepted)
        let d = makeDispatcher(transport)
        d.reportButtonClick("good")
        d.persistNow()
        XCTAssertEqual(2, d._testPendingCount(), "the corrupt file is queued until a cycle reads it")

        XCTAssertTrue(d._testLoadAndSendOnce(), "a corrupt file is not a send failure")

        XCTAssertEqual(0, d._testPendingCount(), "both the corrupt file and the good batch are gone")
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: "\(workDir!)/900_0_\(KGuid.fromUInt64(1).wireHex).kwub"),
            "the corrupt file should have been deleted, not left to retry forever")
        XCTAssertEqual(1, transport.sendCount, "only the parseable batch is uploaded")
    }
}
