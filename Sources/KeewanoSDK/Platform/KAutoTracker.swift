#if canImport(UIKit)

import Foundation
import Network
import ObjectiveC
import UIKit

/// Wires up all of the SDK's automatic event collection to the iOS platform:
///
///  - app foreground/background  -> APP_RESUME / APP_PAUSE (+ flush on background)
///  - view-controller appearance -> WINDOW_OPEN / WINDOW_CLOSE
///  - connectivity changes       -> INTERNET_CONNECTED / INTERNET_DISCONNECTED
///  - memory warnings            -> LOW_MEM_WARNING
///  - uncaught ObjC exceptions   -> ERROR_MSG
///  - control taps               -> BUTTON_CLICK (unless disabled)
///
/// Notes on the approach:
///
///  - Foreground/background come from `UIApplication` notifications; screen transitions come from
///    `UIViewController` swizzling, a view controller being the unit of screen on iOS.
///  - Click capture swizzles `UIApplication.sendAction(_:to:from:for:)` rather than hit-testing the
///    view tree: iOS routes every control action through that one method and hands us the actual
///    `UIControl` that fired, which is both more accurate and far less invasive.
///  - Connectivity comes from `NWPathMonitor`.
///  - Deep links cannot be captured here at all — they arrive through app/scene delegate callbacks
///    the SDK cannot observe without swizzling the app's own delegate, so the app reports them via
///    ``KeewanoSDK/reportDeepLink(_:)``.
/// `@unchecked Sendable` because each mutable field has a single-threaded story of its own:
/// `observers` and `pathMonitor` are written while installing (on the main thread) and read only in
/// `deinit`; `backgroundTaskID` is touched only on the main thread (see `endBackgroundTask`); and
/// `internetReachable` is touched only from `NWPathMonitor`'s serial queue. `dispatcher` is itself
/// `Sendable`. Unchecked, so a field added without such a story breaks the claim silently.
final class KAutoTracker: @unchecked Sendable {

    private let dispatcher: KEventDispatcher
    private let trackButtons: Bool
    private let trackViewControllers: Bool
    private let trackSwiftUINavigation: Bool
    private let trackConnectivity: Bool

    private var observers = [NSObjectProtocol]()
    private var pathMonitor: NWPathMonitor?
    private var internetReachable: Bool?
    private var backgroundTaskID: UIBackgroundTaskIdentifier = .invalid

    init(
        dispatcher: KEventDispatcher,
        trackButtons: Bool,
        trackViewControllers: Bool,
        trackSwiftUINavigation: Bool,
        trackConnectivity: Bool
    ) {
        self.dispatcher = dispatcher
        self.trackButtons = trackButtons
        self.trackViewControllers = trackViewControllers
        self.trackSwiftUINavigation = trackSwiftUINavigation
        self.trackConnectivity = trackConnectivity
    }

    func install() {
        registerLifecycle()
        if trackConnectivity { registerConnectivity() }
        registerMemoryWarnings()
        registerExceptionHandler()

        // Installed on the UI thread, and not only out of tidiness. Each tracker writes its
        // `installed` flag (and `KWindowTracker` its `trackSwiftUINavigation`) into a static that is
        // then read from UIKit callbacks on the main thread; doing
        // the write there too puts the write and every read on one thread, which is what makes the
        // `nonisolated(unsafe)` on those statics a true statement rather than a wish. Since
        // `initialize` may now be called from any thread, the write would otherwise be a cross-thread
        // publish with no barrier of our own.
        //
        // Free on the documented path: `onUIThread` runs inline when the caller is already on main.
        KPlatformHooks.onUIThread { [trackButtons, trackViewControllers, trackSwiftUINavigation] in
            if trackButtons { KControlTracker.install() }
            if trackViewControllers { KWindowTracker.install(trackSwiftUINavigation: trackSwiftUINavigation) }
        }
    }

    deinit {
        observers.forEach { NotificationCenter.default.removeObserver($0) }
        pathMonitor?.cancel()
    }

    // MARK: - Foreground / background

    private func registerLifecycle() {
        // `didBecomeActive` / `didEnterBackground` are what drive APP_RESUME / APP_PAUSE.
        observe(UIApplication.didBecomeActiveNotification) { [weak self] in
            guard let self = self else { return }
            if self.dispatcher.onAppForeground() {
                self.dispatcher.reportAppResume()
            }
        }
        observe(UIApplication.didEnterBackgroundNotification) { [weak self] in
            guard let self = self else { return }
            // Report first, then hand off to the dispatcher: `onAppBackground` flushes, so the pause
            // event needs to already be in the buffer to make it into that flush.
            self.dispatcher.reportAppPause()

            // Take the assertion *before* starting the flush. `onAppBackground` signals the send
            // thread immediately, so an assertion taken afterwards would leave a window in which the
            // app could be suspended mid-write.
            self.beginBackgroundTask()

            guard self.dispatcher.onAppBackground() else {
                self.endBackgroundTask()  // nothing buffered in memory — release straight away
                return
            }

            // The send thread's last act before exiting is the final flush, so "flush finished" is
            // exactly "the thread exited". Join it off the main thread and release the assertion the
            // moment it does, rather than holding the OS's full allowance until expiry.
            Thread.detachNewThread { [weak self] in
                // Marked like the send thread: everything on it is SDK work, so an exception raised
                // here is ours. Only this thread is marked — the `DispatchQueue.main.async` below
                // hops back to the app's main thread, which must stay unmarked.
                KThreadMarker.markCurrentThreadAsOwned()
                self?.dispatcher.persistNow()
                self?.dispatcher.waitForBackgroundFlush(timeout: .now() + Self.backgroundFlushTimeoutSeconds)
                DispatchQueue.main.async { MainActor.assumeIsolated { self?.endBackgroundTask() } }
            }
        }
        // A terminating app gets one last flush; the OS gives us only a moment, and the dispatcher's
        // `stop()` bounds its own wait, so this cannot hang teardown.
        observe(UIApplication.willTerminateNotification) { [weak self] in
            _ = self?.dispatcher.onAppBackground()
            self?.dispatcher.persistNow()
        }
    }

    /// Ceiling on how long we wait for the flush. Comfortably under the ~30s the OS grants, and the
    /// send thread is itself bounded by the network timeouts, so this is a backstop rather than the
    /// expected path.
    private static let backgroundFlushTimeoutSeconds = 20.0

    /// Takes the background assertion, with the expiration handler as a backstop. UIKit hands back
    /// `.invalid` when background time is not granted, which `endBackgroundTask` then treats as a
    /// no-op.
    @MainActor private func beginBackgroundTask() {
        guard backgroundTaskID == .invalid else { return }
        backgroundTaskID = UIApplication.shared.beginBackgroundTask(withName: "com.keewano.sdk.flush") { [weak self] in
            // The OS is about to reclaim our time: release now, or the app is killed.
            self?.endBackgroundTask()
        }
    }

    /// Idempotent, and called only on the main thread — from the notification observer, from the
    /// waiter's `DispatchQueue.main.async`, and from UIKit's expiration handler — so the three
    /// writers of `backgroundTaskID` are serialised without a lock.
    @MainActor private func endBackgroundTask() {
        guard backgroundTaskID != .invalid else { return }

        // Inform the system that the task is complete
        UIApplication.shared.endBackgroundTask(backgroundTaskID)

        // Reset the identifier back to invalid
        backgroundTaskID = .invalid
    }

    /// Registers a main-actor handler for `name`.
    ///
    /// The observer is registered with `queue: .main`, so the handler genuinely runs there and the
    /// `assumeIsolated` below cannot fail — which is what lets the lifecycle handlers touch
    /// `UIApplication.shared` (main-actor isolated) directly.
    private func observe(_ name: Notification.Name, _ handler: @escaping @MainActor @Sendable () -> Void) {
        let token = NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { handler() }
        }
        observers.append(token)
    }

    // MARK: - Connectivity

    private func registerConnectivity() {
        let monitor = NWPathMonitor()
        pathMonitor = monitor
        monitor.pathUpdateHandler = { [weak self] path in
            self?.updateReachability(path.status == .satisfied)
        }
        monitor.start(queue: DispatchQueue(label: "com.keewano.sdk.network-path"))
    }

    private func updateReachability(_ connected: Bool) {
        // `pathUpdateHandler` fires once on start with the current path, and then on every change;
        // this de-dupes so we only report actual transitions.
        if internetReachable == connected { return }
        internetReachable = connected
        if connected {
            dispatcher.reportInternetConnected()
        } else {
            dispatcher.reportInternetDisconnected()
        }
    }

    // MARK: - Memory warnings

    private func registerMemoryWarnings() {
        observe(UIApplication.didReceiveMemoryWarningNotification) { [weak self] in
            self?.dispatcher.reportLowMemory()
        }
    }

    // MARK: - Uncaught exceptions

    /// Installs an `NSException` handler, chaining to whatever was already there so we never swallow
    /// another reporter's crash handling.
    ///
    /// Caveat worth knowing: this only sees Objective-C exceptions. Swift runtime traps
    /// (`fatalError`, forced-unwrap of nil, array bounds) and fatal signals terminate the process
    /// without running it — those are covered on the next launch by ``KProcessExitReporter``.
    private func registerExceptionHandler() {
        let previous = NSGetUncaughtExceptionHandler()
        KExceptionHandlerBox.previous = previous
        KExceptionHandlerBox.dispatcher = dispatcher
        NSSetUncaughtExceptionHandler { exception in
            if let d = KExceptionHandlerBox.dispatcher {
                if KExceptionHandlerBox.isOurOwnFault() {
                    // Don't report the SDK's own crash as if it were an app error — but still chain,
                    // so we never swallow it.
                    NSLog("[KeewanoSDK] The SDK crashed; not reporting it as an app error.")
                } else {
                    let name = exception.name.rawValue
                    let reason = exception.reason ?? ""
                    let stack = exception.callStackSymbols
                    d.logError("Caught exception \(name): \(reason)\n\(stack.joined(separator: "\n"))")
                    // Persist synchronously on the crashing thread. `sendNow()` only signals the send
                    // thread, which would have to win a race against process death — so the report
                    // describing the crash would be the event least likely to survive it. The upload
                    // still happens asynchronously on the next launch; only the write must be sync.
                    d.persistNow()
                }
            }
            KExceptionHandlerBox.previous?(exception)
        }
    }

}

/// The C function pointer `NSSetUncaughtExceptionHandler` takes cannot capture context, so the state
/// it needs lives here.
/// `internal` rather than `private` so ``isOurOwnFault(_:)`` can be unit-tested. It decides whether a
/// crash is reported at all, so getting it wrong silently loses crashes — it is worth pinning.
enum KExceptionHandlerBox {
    // Written once while `initialize` installs the handler, then read from the C handler on whichever
    // thread happens to crash. That reader rules out both a lock (the process is already dying) and
    // any actor isolation (a crash is not confined to a thread), which is why these are asserted
    // rather than protected.
    nonisolated(unsafe) static var previous: (@convention(c) (NSException) -> Void)?
    nonisolated(unsafe) static var dispatcher: KEventDispatcher?

    /// True when the exception was raised on a thread the SDK owns, so we can avoid reporting our own
    /// bug as if it were the host app's error.
    ///
    /// Reads the thread mark rather than the call stack. `callStackSymbols` can only identify the SDK
    /// while symbols survive, and in a shipped app they do not: linked statically — the default for
    /// SwiftPM and CocoaPods alike — the SDK has no image of its own, and archiving strips every
    /// mangled symbol that named it. The mark is independent of symbols, linkage and distribution
    /// channel. See ``KThreadMarker``.
    ///
    /// The uncaught-exception handler runs on the thread that raised, which is what makes a
    /// thread-local answer the right question here.
    ///
    /// **Scope, deliberately narrow.** Only the SDK's own threads are marked. An exception raised
    /// inside the public reporting API or a swizzled UIKit callback runs on one of the app's threads
    /// and reads as the app's fault. Covering those means setting and clearing a mark around every
    /// entry and exit — and an ObjC exception unwinding through a Swift frame runs neither `defer` nor
    /// any cleanup after the throw point, so such a mark would leak and stay set, after which the
    /// host's own crashes would be silently discarded as ours. Under-reporting is the safe direction.
    static func isOurOwnFault() -> Bool {
        KThreadMarker.isCurrentThreadOwned
    }
}

#endif
