import XCTest

@testable import KeewanoSDK

/// `onUIThread` is what lets `initialize` be called from any thread, so both of its branches are
/// worth pinning: inline when the caller is already on the main thread, hopped to it otherwise.
final class KPlatformHooksTest: XCTestCase {

    /// The closure is `@Sendable` under Swift 6, so these tests observe a box rather than a captured
    /// `var`.
    private final class Flag: @unchecked Sendable {
        var value = false
    }

    /// The documented path (app delegate). Running inline is what keeps ordering identical to how the
    /// SDK behaved before the hop existed — a deferred block here would land after
    /// `didFinishLaunchingWithOptions` returned, for every app.
    func testRunsInlineWhenAlreadyOnTheMainThread() {
        XCTAssertTrue(Thread.isMainThread, "XCTest runs the test body on the main thread")

        let ran = Flag()
        KPlatformHooks.onUIThread { ran.value = true }

        XCTAssertTrue(ran.value, "must run synchronously, not be scheduled for later")
    }

    /// Unconditional now: the closure is `@MainActor`, so it lands on the main thread on every
    /// platform. It used to run inline where UIKit was unavailable, which was only ever a concession
    /// to Linux — no longer a target, and the inconsistency was not worth keeping.
    func testABackgroundCallerLandsOnTheMainThread() {
        let done = expectation(description: "work ran")
        let ranOnMain = Flag()

        DispatchQueue.global().async {
            XCTAssertFalse(Thread.isMainThread)
            KPlatformHooks.onUIThread {
                ranOnMain.value = Thread.isMainThread
                done.fulfill()
            }
        }
        wait(for: [done], timeout: 5)

        XCTAssertTrue(ranOnMain.value, "UIScreen/UIDevice are main-actor isolated; work must land on main")
    }

    /// The hop must not block its caller — a synchronous hop would deadlock whenever the main thread
    /// is itself waiting on the calling thread.
    func testDoesNotBlockABackgroundCaller() {
        let workRan = expectation(description: "work ran")
        let callerReturned = expectation(description: "caller returned")
        // Occupy the main thread so the hopped block cannot run until we stop waiting.
        let releaseMain = DispatchSemaphore(value: 0)

        DispatchQueue.global().async {
            KPlatformHooks.onUIThread { workRan.fulfill() }
            // Reached while main is still blocked below: the call scheduled rather than waited.
            callerReturned.fulfill()
            releaseMain.signal()
        }

        XCTAssertEqual(
            .success, releaseMain.wait(timeout: .now() + 5),
            "onUIThread blocked its caller while the main thread was busy")
        wait(for: [callerReturned, workRan], timeout: 5)
    }
}
