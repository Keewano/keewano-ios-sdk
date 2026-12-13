import XCTest

@testable import KeewanoSDK

/// The send thread's hand-off across background/foreground. Apps toggle constantly, and each
/// foreground builds a fresh thread that must wait for the stopped one before running the loop: two
/// loops at once would upload and persist concurrently, and no loop after a foreground would stall
/// uploads for the rest of the session.
final class KSendThreadTest: XCTestCase {

    func testRapidTogglingNeverRunsTwoLoopsAndEndsWithOneRunning() {
        let thread = KSendThread()
        let probe = LoopProbe()
        thread.setBody { [weak thread] in
            probe.enter()
            defer { probe.leave() }
            while let thread, !thread.isCancelled { _ = thread.wait(1) }
            // Like the real loop's exit flush: a cancelled loop takes a moment to finish, so a
            // replacement that did not wait for it would overlap.
            usleep(200)
        }
        thread.start()
        XCTAssertTrue(probe.waitUntil { $0 == 1 }, "the first loop never started")

        // Many rounds, with pauses of varying length after some backgrounds and some foregrounds, so
        // the threads also hand over midway instead of only racing the flags: without the pause after
        // a foreground, the new thread always finds the app backgrounded again and never runs the loop.
        // Fewer rounds missed the overlap on a fast machine.
        for i in 0..<20_000 {
            _ = thread.onAppBackground()
            thread.signal()
            if i % 7 == 0 { usleep(UInt32(i % 300)) }
            _ = thread.onAppForeground()
            if i % 5 == 0 { usleep(UInt32((i * 7) % 300)) }
        }

        XCTAssertTrue(probe.waitUntil { $0 == 1 }, "no loop running after the last foreground")
        XCTAssertEqual(1, probe.maxRunning, "two send loops ran at the same time")

        _ = thread.onAppBackground()
        thread.signal()
        XCTAssertTrue(thread.waitForBackgroundFlush(timeout: .now() + 5), "the stopped loop never exited")
        XCTAssertTrue(probe.waitUntil { $0 == 0 }, "a loop is still running after the background")
        XCTAssertEqual(1, probe.maxRunning, "two send loops ran at the same time")
        thread.stop()
    }

    /// The first foreground, at launch, is not a resume: it must not start a second loop.
    func testForegroundWithoutABackgroundIsNotAResume() {
        let thread = KSendThread()
        let probe = LoopProbe()
        thread.setBody { [weak thread] in
            probe.enter()
            defer { probe.leave() }
            while let thread, !thread.isCancelled { _ = thread.wait(1) }
        }
        thread.start()
        XCTAssertTrue(probe.waitUntil { $0 == 1 })

        XCTAssertFalse(thread.onAppForeground())
        usleep(50_000)
        XCTAssertEqual(1, probe.maxRunning)
        thread.stop()
    }
}

/// Counts the send loops running at once, from whichever threads run them.
private final class LoopProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var running = 0
    private var peak = 0

    func enter() {
        lock.lock(); defer { lock.unlock() }
        running += 1
        peak = max(peak, running)
    }

    func leave() {
        lock.lock(); defer { lock.unlock() }
        running -= 1
    }

    /// The most loops ever seen running at once.
    var maxRunning: Int {
        lock.lock(); defer { lock.unlock() }
        return peak
    }

    /// Polls until `condition` holds for the number of loops running, or 5 s pass.
    func waitUntil(_ condition: (_ running: Int) -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline {
            lock.lock(); let met = condition(running); lock.unlock()
            if met { return true }
            usleep(1_000)
        }
        return false
    }
}
