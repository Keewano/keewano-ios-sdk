import Foundation

/// Minimal analogue of .NET's `AutoResetEvent`. `set()` releases exactly one waiter (or arms the next
/// `waitOne` if none is waiting); `waitOne` blocks up to `timeoutMillis` and auto-resets on return.
///
/// Used by the dispatcher's background send thread to sleep until new data is ready.
final class KAutoResetEvent: @unchecked Sendable {
    private let cond = NSCondition()
    private var signaled = false

    func set() {
        cond.lock()
        signaled = true
        cond.signal()
        cond.unlock()
    }

    /// Returns true if the event was signaled, false if the wait timed out.
    /// If `timeoutMillis` is 0 then wait forever or until `set()` is called.
    @discardableResult
    func waitOne(_ timeoutMillis: Int64) -> Bool {
        cond.lock()
        defer { cond.unlock() }
        if !signaled {
            if timeoutMillis == 0 {
                while !signaled { cond.wait() }
            } else {
                let deadline = Date(timeIntervalSinceNow: Double(timeoutMillis) / 1000.0)
                while !signaled {
                    // If wait(until:) returns false, the timeout expired.
                    // We must break out immediately.
                    // If true then either signaled or some spurious wakeup happened so check signaled.
                    if !cond.wait(until: deadline) {
                        break
                    }
                }
            }
        }
        let wasSignaled = signaled
        signaled = false
        return wasSignaled
    }
}
