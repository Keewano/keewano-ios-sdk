import Foundation

/// The seam between the platform-neutral facade and the UIKit/MetricKit layer.
///
/// The facade calls these unconditionally; where a platform doesn't provide the underlying framework
/// they compile to no-ops, so the whole module (facade included) still builds on Linux. Everything
/// that touches UIKit lives behind this boundary.
enum KPlatformHooks {

    // Retained for the process lifetime: the tracker owns notification observers, a network path
    // monitor and the frame-timestamp timer, and the reporter stays subscribed to MetricKit — all of
    // which must outlive `initialize`. Typed `AnyObject` so this declaration needs no availability
    // annotation of its own.
    // Written and read only from inside `KeewanoSDK.initialize`, which holds `initLock` for its whole
    // body, so these are already serialised — `nonisolated(unsafe)` just says so to the compiler.
    nonisolated(unsafe) private static var autoTracker: AnyObject?
    nonisolated(unsafe) private static var exitReporter: AnyObject?

    static func installAutoTracker(dispatcher: KEventDispatcher, config: KeewanoConfig) {
        #if canImport(UIKit)
        guard autoTracker == nil else { return }
        let tracker = KAutoTracker(
            dispatcher: dispatcher,
            trackButtons: !config.disableButtonTracking,
            trackViewControllers: !config.disableViewControllerTracking,
            trackSwiftUINavigation: !config.disableSwiftUINavigationTracking,
            trackConnectivity: !config.disableConnectivityTracking
        )
        autoTracker = tracker
        tracker.install()
        #endif
    }

    /// Runs `work` where the platform's UI-thread-only APIs may legally be touched, and returns once
    /// it is either done or scheduled.
    ///
    /// `initialize` must be callable from any thread — the same guarantee the Android SDK makes, and
    /// for the same reason: an app should not have to marshal to a particular thread to start
    /// analytics. Everything in the init path is thread-safe *except* reading the device facts, which
    /// goes through `UIScreen`/`UIDevice`; both are `NS_SWIFT_UI_ACTOR` (`@MainActor` in Swift), so
    /// reading them off the main thread is undefined even though it happens to work today.
    ///
    /// The `isMainThread` test is not an optimization. Without it, an app calling from
    /// `didFinishLaunchingWithOptions` — the documented path, and effectively every app — would also
    /// have its launch events deferred until after that method returned. The check keeps that path
    /// byte-for-byte as it is now, and confines the hop to callers that actually need it.
    ///
    /// `async`, never `DispatchQueue.main.sync`: a sync hop deadlocks if the main thread is itself
    /// waiting on the calling thread, and an analytics SDK does not get to hang its host.
    ///
    /// The closure is `@MainActor`, which is what lets `KDeviceInfo` and the trackers read `UIScreen`,
    /// `UIDevice` and `navigationItem` — all main-actor isolated — without the compiler having to take
    /// anyone's word for it.
    static func onUIThread(_ work: @escaping @MainActor @Sendable () -> Void) {
        if Thread.isMainThread {
            // `assumeIsolated` is a precondition, not a check — off the main thread it terminates the
            // process. It is safe *here* and essentially nowhere else in this SDK, because the line
            // above has just established the condition it asserts.
            MainActor.assumeIsolated(work)
        } else {
            // Same reasoning on the other side: the block is being handed to the main queue, so by the
            // time it runs the assumption holds.
            DispatchQueue.main.async { MainActor.assumeIsolated(work) }
        }
    }

    static func startProcessExitReporting(storage: KStorage, report: @escaping (String) -> Void) {
        #if canImport(MetricKit)
        guard exitReporter == nil else { return }
        // MetricKit diagnostic payloads need iOS 14, which the iOS 15 deployment floor guarantees —
        // no availability check required.
        let reporter = KProcessExitReporter(storage: storage, report: report)
        exitReporter = reporter
        reporter.start()
        #endif
    }
}
