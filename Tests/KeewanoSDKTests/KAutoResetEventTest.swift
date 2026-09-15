import XCTest
@testable import KeewanoSDK

/// Behavioural tests for the `KAutoResetEvent` wait/signal primitive.
final class KAutoResetEventTest: XCTestCase {

    func testWaitOneTimesOutAndReturnsFalseWhenUnsignaled() {
        XCTAssertFalse(KAutoResetEvent().waitOne(50))
    }

    func testSetIsRememberedUntilConsumedThenAutoResets() {
        let e = KAutoResetEvent()
        e.set()
        XCTAssertTrue(e.waitOne(50))  // consumes the signal
        XCTAssertFalse(e.waitOne(50))  // auto-reset: no longer signaled
    }

    func testAConcurrentSetWakesAWaiter() {
        let e = KAutoResetEvent()
        Thread.detachNewThread {
            Thread.sleep(forTimeInterval: 0.1)
            e.set()
        }
        XCTAssertTrue(e.waitOne(3_000))
    }

    func testTimeoutOfZeroWaitsUntilSet() {
        let e = KAutoResetEvent()
        Thread.detachNewThread {
            Thread.sleep(forTimeInterval: 0.1)
            e.set()
        }
        // 0 means "wait indefinitely until set()" per the current contract.
        XCTAssertTrue(e.waitOne(0))
    }
}
