import XCTest
#if canImport(UIKit)
import UIKit
#endif

@testable import KeewanoSDK

/// The mark that tells an uncaught exception apart from the host app's.
///
/// It decides whether a crash is reported at all, so both directions matter: a missing mark means the
/// SDK's own crash is filed against the app, and a stray one means the app's crash is discarded.
final class KThreadMarkerTest: XCTestCase {

    func testAnUnmarkedThreadIsNotOwned() {
        XCTAssertFalse(KThreadMarker.isCurrentThreadOwned, "the test runner's thread is not the SDK's")
    }

    func testMarkingTheCurrentThreadTakesEffect() {
        let done = expectation(description: "marked")
        // On a thread of its own: the mark is permanent, so marking the test runner's thread would
        // leak into every test that follows.
        Thread.detachNewThread {
            XCTAssertFalse(KThreadMarker.isCurrentThreadOwned)
            KThreadMarker.markCurrentThreadAsOwned()
            XCTAssertTrue(KThreadMarker.isCurrentThreadOwned)
            done.fulfill()
        }
        wait(for: [done], timeout: 5)
    }

    /// The mark has to be per-thread — a process-wide flag would attribute the app's crashes on every
    /// other thread to the SDK.
    func testTheMarkDoesNotLeakToOtherThreads() {
        let marked = expectation(description: "marked")
        let checked = expectation(description: "checked")
        let proceed = DispatchSemaphore(value: 0)

        Thread.detachNewThread {
            KThreadMarker.markCurrentThreadAsOwned()
            marked.fulfill()
            proceed.wait()  // stay alive while the other thread checks
        }
        wait(for: [marked], timeout: 5)

        Thread.detachNewThread {
            XCTAssertFalse(KThreadMarker.isCurrentThreadOwned, "a sibling thread must not see the mark")
            checked.fulfill()
        }
        wait(for: [checked], timeout: 5)
        proceed.signal()

        XCTAssertFalse(KThreadMarker.isCurrentThreadOwned, "nor must the thread that spawned it")
    }

    /// End to end: the dispatcher's send thread really is marked in production code.
    ///
    /// Observed from inside `sendBatch`, which the dispatcher calls on that thread — so this pins the
    /// actual wiring rather than re-testing `KThreadMarker` in isolation.
    func testTheDispatchersSendThreadIsMarked() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).path
        let fake = FakeTransport(result: .unreachable)
        let d = KEventDispatcher(
            workingDirectory: dir, endpoint: "https://example.test", appSecret: "t",
            initialConsent: .notRequired, installId: KGuid.newGuid(), initialUserId: KGuid.empty,
            dataSessionId: KGuid.newGuid(), network: fake, startSendThread: false, flushIntervalMs: 50)
        defer {
            d.stop()
            try? FileManager.default.removeItem(atPath: dir)
        }

        d.reportButtonClick("buy")
        d.persistNow()
        d._testStartSendThread()

        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline && fake.sawOwnedThread == nil { usleep(20_000) }

        XCTAssertEqual(true, fake.sawOwnedThread, "the send thread should carry the SDK's own-thread mark")
    }

    /// The send thread is replaced on every foreground, and the replacement has to be marked too.
    ///
    /// This is the path that was missed once already: `spawnSendThread` marks the thread it creates,
    /// but `onAppForeground` builds a *fresh* `JoinableThread` that ends in `sendThreadFunc()`. Without
    /// its own mark the send loop comes back unmarked — and since apps background constantly, it would
    /// spend most of a real session that way.
    func testTheRestartedSendThreadIsMarked() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).path
        // `.accepted` keeps the retry backoff out of the way, so each phase's send happens promptly.
        let fake = FakeTransport(result: .accepted)
        let d = KEventDispatcher(
            workingDirectory: dir, endpoint: "https://example.test", appSecret: "t",
            initialConsent: .notRequired, installId: KGuid.newGuid(), initialUserId: KGuid.empty,
            dataSessionId: KGuid.newGuid(), network: fake, flushIntervalMs: 50)
        defer {
            d.stop()
            try? FileManager.default.removeItem(atPath: dir)
        }

        // Phase 1: the thread `spawnSendThread` created.
        d.reportButtonClick("before-background")
        d.persistNow()
        d.sendNow()
        XCTAssertTrue(waitForSend(fake), "the original send thread never sent")
        XCTAssertEqual(true, fake.sawOwnedThread, "the original send thread should be marked")

        // Background, then foreground: the dispatcher tears the thread down and builds another.
        _ = d.onAppBackground()
        fake.resetObservations()
        XCTAssertTrue(d.onAppForeground(), "the dispatcher should have restarted its send thread")

        // Phase 2: whatever sends now is the replacement — the old thread was joined before it ran.
        d.reportButtonClick("after-foreground")
        d.persistNow()
        d.sendNow()
        XCTAssertTrue(waitForSend(fake), "the restarted send thread never sent")
        XCTAssertEqual(true, fake.sawOwnedThread, "the restarted send thread should be marked")
    }

    private func waitForSend(_ fake: FakeTransport, timeout: TimeInterval = 5) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if fake.sawOwnedThread != nil { return true }
            usleep(20_000)
        }
        return false
    }

    #if canImport(UIKit)
    /// The other SDK-owned thread: the one `KAutoTracker` detaches on backgrounding to run the final
    /// flush without blocking the main thread.
    ///
    /// Observed through the dispatcher's injectable clock, which `persistNow` reaches via
    /// `swapBatches` — so the reading is taken on whichever thread actually performed the flush,
    /// rather than on a stand-in.
    @MainActor
    func testTheBackgroundFlushThreadIsMarked() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).path
        let marks = MarkLog()
        let d = KEventDispatcher(
            workingDirectory: dir, endpoint: "https://example.test", appSecret: "t",
            initialConsent: .notRequired, installId: KGuid.newGuid(), initialUserId: KGuid.empty,
            dataSessionId: KGuid.newGuid(),
            now: {
                marks.record(KThreadMarker.isCurrentThreadOwned)
                return 1_700_000_000
            },
            network: FakeTransport(result: .unreachable), startSendThread: false)
        defer {
            d.stop()
            try? FileManager.default.removeItem(atPath: dir)
        }

        // Kept alive for the test: the tracker owns the notification observers, and on deinit it
        // removes them again, so it does not leak into other tests.
        let tracker = KAutoTracker(
            dispatcher: d, trackButtons: false, trackViewControllers: false,
            trackSwiftUINavigation: false, trackConnectivity: false)
        tracker.install()

        // Something must be buffered, or `onAppBackground` reports nothing to flush and never detaches.
        d.reportButtonClick("buy")

        NotificationCenter.default.post(name: UIApplication.didEnterBackgroundNotification, object: nil)

        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline && !marks.sawOwnedThread {
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        }

        XCTAssertTrue(
            marks.sawOwnedThread,
            "the detached background-flush thread should carry the mark (readings: \(marks.all))")
        withExtendedLifetime(tracker) {}
    }
    #endif
}

/// Collects the mark as seen from whichever thread called the dispatcher's clock. Readings come from
/// the main thread and the detached flush thread, so it needs a lock.
private final class MarkLog: @unchecked Sendable {
    private let lock = NSLock()
    private var readings = [Bool]()

    func record(_ owned: Bool) {
        lock.lock(); defer { lock.unlock() }
        readings.append(owned)
    }
    var all: [Bool] {
        lock.lock(); defer { lock.unlock() }
        return readings
    }
    var sawOwnedThread: Bool { all.contains(true) }
}
