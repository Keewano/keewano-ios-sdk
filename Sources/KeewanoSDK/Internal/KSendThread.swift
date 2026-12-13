import Foundation

/// The dispatcher's background send thread: starting it, waking it, and handing it over across the
/// app's background/foreground transitions.
///
/// The idea of the background / foreground flow is that background signals the current running
/// thread to stop and saves it as the stopping thread. If foreground is then called it creates a new
/// thread that waits for the previous one to complete before starting its own processing. Only then
/// does the new thread run the body (not before checking whether background happened again). The new
/// thread toggles the cancelled flag back to false, so the previous one does not, by mistake, keep
/// running.
///
/// Only the newest thread may run the body. A thread still waiting to start when a later foreground
/// replaces it exits instead: otherwise it would run alongside its replacement, which did not wait for
/// it, and the replacement's reset of the cancelled flag would keep both running.
///
/// `@unchecked Sendable`: `body`, `thread`, `generation`, `stoppingThread`, `isAppPaused` and
/// `cancelled` are guarded by `lock`. `lock` is a leaf: nothing else is taken while it is held.
/// `cancelled` is a locked `Bool` rather than a `Synchronization.Atomic` because `Atomic` needs iOS 18
/// and the SDK supports iOS 15.
final class KSendThread: @unchecked Sendable {

    private let lock = NSLock()
    private let wake = KAutoResetEvent()
    // Used to signal to the thread to exit.
    private var cancelled = false
    private var body: (@Sendable () -> Void)?
    private var thread: JoinableThread?
    /// Counts the threads `onAppForeground` creates; a thread runs the body only if it is the latest.
    private var generation = 0
    private var stoppingThread: JoinableThread?
    // Flag used by app background / foreground events processing to determine what was fired last.
    private var isAppPaused = false

    /// What each thread runs. Set once, before the first `start()`; the dispatcher can only build it
    /// (it captures the dispatcher) after its own init has set every field.
    func setBody(_ body: @escaping @Sendable () -> Void) {
        lock.lock(); self.body = body; lock.unlock()
    }

    /// Starts the first thread. Call it once, at init, before any foreground: it does not take part in
    /// the generation hand-off, so a later call could run alongside a foreground's thread.
    func start() {
        lock.lock(); let body = self.body; lock.unlock()
        let t = JoinableThread {
            // Marked once, for the life of the thread: everything that runs here is SDK code, so an
            // uncaught exception raised on this thread is ours. See `KThreadMarker` for why this is a
            // thread mark rather than a look at the call stack.
            KThreadMarker.markCurrentThreadAsOwned()
            body?()
        }
        t.name = "Keewano-Send"
        lock.lock(); thread = t; lock.unlock()
        t.start()
    }

    func stop() {
        lock.lock()
        cancelled = true
        let t = thread
        lock.unlock()
        wake.set()
        t?.join(timeout: .now() + 2)
    }

    var isCancelled: Bool {
        lock.lock(); defer { lock.unlock() }
        return cancelled
    }

    /// Wakes the thread from `wait(_:)`.
    func signal() { wake.set() }

    /// Parks the calling thread until `signal()` or `timeoutMillis`. True if it was signalled.
    func wait(_ timeoutMillis: Int64) -> Bool { wake.waitOne(timeoutMillis) }

    /// Called when the app enters the foreground. Returns true if switched from background to
    /// foreground - on startup will return false.
    func onAppForeground() -> Bool {
        lock.lock()
        if !isAppPaused {
            lock.unlock()
            return false
        }
        isAppPaused = false
        if stoppingThread != nil && stoppingThread !== thread {
            lock.unlock()
            return true
        }
        let currentStoppingThread = stoppingThread
        let body = self.body
        generation += 1
        let myGeneration = generation
        let t = JoinableThread { [weak self, currentStoppingThread] in
            // Marked once, for the life of the thread: everything that runs here is SDK code, so an
            // uncaught exception raised on this thread is ours. See `KThreadMarker` for why this is a
            // thread mark rather than a look at the call stack.
            KThreadMarker.markCurrentThreadAsOwned()

            currentStoppingThread?.join()
            guard let self else { return }
            self.lock.lock()
            self.stoppingThread = nil
            if self.isAppPaused || self.generation != myGeneration {
                self.lock.unlock()
                return
            }
            self.cancelled = false
            self.lock.unlock()
            body?()
        }
        t.name = "Keewano-Send"
        thread = t
        lock.unlock()
        t.start()
        wake.set()  // Wake up the thread when app comes back
        return true
    }

    /// Called when the app enters the background. Returns true if this call cancelled the running
    /// thread, which the caller then wakes (after any reads it needs) so it observes the cancellation
    /// promptly and flushes on its way out.
    func onAppBackground() -> Bool {
        lock.lock(); defer { lock.unlock() }
        if isAppPaused || stoppingThread != nil {
            isAppPaused = true
            return false
        }
        isAppPaused = true
        stoppingThread = thread
        cancelled = true
        return true
    }

    /// Blocks until the thread stopped by `onAppBackground()` has exited, or `timeout` elapses.
    /// - Returns: true if it exited (or nothing was running), false if the wait timed out.
    func waitForBackgroundFlush(timeout: DispatchTime) -> Bool {
        lock.lock()
        let stopping = stoppingThread
        lock.unlock()
        guard let stopping else { return true }  // nothing was running — already done
        return stopping.join(timeout: timeout)
    }
}
