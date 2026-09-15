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

        // Installed on the UI thread, and not only out of tidiness. Each tracker publishes its
        // dispatcher into a static that is then read from UIKit callbacks on the main thread; doing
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
    /// channel.	dMarker``.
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

// MARK: - Control (button) tracking

/// Automatic click tracking, by swizzling `UIApplication.sendAction(_:to:from:for:)` — the single
/// funnel every `UIControl` action passes through.
///
/// iOS hands us the sender directly, so there is no need to hit-test or walk the view hierarchy.
enum KControlTracker {

    // Written once by `install`, which `KAutoTracker` runs on the main thread, and read only from the
    // swizzled `sendAction` — also main-thread. One thread for the write and every read.
    nonisolated(unsafe) private static var installed = false

    static func install() {
        guard !installed else { return }
        installed = true

        let cls: AnyClass = UIApplication.self
        let original = #selector(UIApplication.sendAction(_:to:from:for:))
        let replacement = #selector(UIApplication.keewano_sendAction(_:to:from:for:))
        guard let originalMethod = class_getInstanceMethod(cls, original),
            let replacementMethod = class_getInstanceMethod(cls, replacement)
        else { return }
        method_exchangeImplementations(originalMethod, replacementMethod)
    }

    @MainActor static func report(sender: Any?) {
        guard let control = sender as? UIControl else { return }
        // Straight to the facade. It drops calls made before initialization with a warning, so there
        // is nothing for this layer to gate on.
        KeewanoSDK.reportButtonClick(name(of: control))
    }

    /// Prefers the accessibility identifier, then the accessibility label, then a button's title,
    /// falling back to the class name.
    @MainActor private static func name(of control: UIControl) -> String {
        if let id = control.accessibilityIdentifier, !id.isEmpty { return id }
        return String(describing: type(of: control))
    }
}

private extension UIApplication {
    /// After the swizzle this selector holds the *original* implementation, so calling it here
    /// performs the real `sendAction`.
    @objc func keewano_sendAction(_ action: Selector, to target: Any?, from sender: Any?, for event: UIEvent?) -> Bool {
        KControlTracker.report(sender: sender)
        return keewano_sendAction(action, to: target, from: sender, for: event)
    }
}

// MARK: - View-controller (window) tracking

/// Reports WINDOW_OPEN / WINDOW_CLOSE for view-controller transitions, by swizzling
/// `viewDidAppear`/`viewDidDisappear`.
///
/// A `UIViewController` is the unit of screen on iOS, so its appearance is what a "window" means
/// here.
enum KWindowTracker {

    // As in `KControlTracker`: written once by `install` on the main thread, read from the swizzled
    // appearance callbacks on the main thread.
    nonisolated(unsafe) private static var installed = false
    /// See ``KeewanoConfig/disableSwiftUINavigationTracking``. `internal` so tests can exercise both
    /// settings without reinstalling the swizzle, which is one-shot per process.
    nonisolated(unsafe) static var trackSwiftUINavigation = true

    static func install(trackSwiftUINavigation: Bool = true) {
        guard !installed else { return }
        installed = true
        Self.trackSwiftUINavigation = trackSwiftUINavigation

        swizzle(#selector(UIViewController.viewDidAppear(_:)), #selector(UIViewController.keewano_viewDidAppear(_:)))
        swizzle(
            #selector(UIViewController.viewDidDisappear(_:)), #selector(UIViewController.keewano_viewDidDisappear(_:)))
    }

    private static func swizzle(_ original: Selector, _ replacement: Selector) {
        let cls: AnyClass = UIViewController.self
        guard let originalMethod = class_getInstanceMethod(cls, original),
            let replacementMethod = class_getInstanceMethod(cls, replacement)
        else { return }
        method_exchangeImplementations(originalMethod, replacementMethod)
    }

    @MainActor static func reportOpen(_ controller: UIViewController) {
        guard let name = name(of: controller) else { return }
        KeewanoSDK.reportWindowOpen(name)
    }

    @MainActor static func reportClose(_ controller: UIViewController) {
        guard let name = name(of: controller) else { return }
        KeewanoSDK.reportWindowClose(name)
    }

    /// The event name for `controller`, or nil for anything that is not one of the app's own screens
    /// (UIKit's containers and internals would otherwise bury the real screens in noise).
    ///
    /// `internal` rather than `private` so the classification can be unit-tested directly against real
    /// controller instances; it is not part of the public API.
    @MainActor static func name(of controller: UIViewController) -> String? {
        let cls: AnyClass = type(of: controller)
        let className = String(describing: cls)

        // Provenance, not spelling. Testing `className.hasPrefix("UI")` looks like "is this UIKit's?"
        // but actually asks "is this class *named* like UIKit's?", and silently discarded every app
        // screen called `UIProfileViewController` or similar. Where the class was compiled answers the
        // real question.
        if isAppOwned(cls) {
            // Underscore-prefixed classes are private implementation detail wherever they come from.
            return className.hasPrefix("_") ? nil : className
        }

        // Apple-owned from here on. The only ones that are the app's own screens are SwiftUI's
        // hosting controllers; UIKit's containers (`UINavigationController`, `UITabBarController`)
        // and SwiftUI's own (`UIKitNavigationController`) are structure, not screens.
        guard className.contains("HostingController") else { return nil }

        // Note: a SwiftUI root reports twice — once as the outer host (by its root view type) and once
        // as the stack's first entry (by title). Suppressing the outer one by testing for children
        // does not work: SwiftUI has not attached them yet when `viewDidAppear` fires. Both names are
        // truthful, so they are left alone rather than filtered by a rule that only appears to work.

        // Prefer the hosted view's type: it comes from code, so it is identical in every locale.
        if let hosted = hostedViewName(className), !Self.erasedViewNames.contains(hosted) {
            return hosted
        }

        // Type-erased — a `NavigationStack` destination, or an explicit `AnyView` root. SwiftUI throws
        // the concrete type away before the controller ever sees it (its stored content really is
        // `AnyView`), so the navigation title is the only identity left. It is display text and
        // usually localized, which is why an app can turn this off and report stable keys itself.
        guard trackSwiftUINavigation else { return nil }
        guard let title = controller.navigationItem.title else { return nil }

        // A title that carries no word is not a name. Note what is being stripped: UIKit renders a
        // whitespace-only title as “   ” — typographic quotes wrapped around the spaces, on any
        // controller, not just SwiftUI's — so an "empty" title never actually arrives empty, and a
        // plain `isEmpty` check would let it through as a screen called “   ”. Quotes and whitespace
        // are stripped only to decide *whether* a name exists; the title itself is reported untouched,
        // so a deliberately quoted one is not silently rewritten.
        guard !title.trimmingCharacters(in: Self.blankTitleCharacters).isEmpty else { return nil }
        return title
    }

    /// Whitespace plus the quote marks UIKit adds around an otherwise-empty title.
    private static let blankTitleCharacters = CharacterSet.whitespacesAndNewlines
        .union(CharacterSet(charactersIn: "\u{201C}\u{201D}\"'"))

    /// Root-view type names that carry no information, so a navigation title is preferable.
    private static let erasedViewNames: Set<String> = ["AnyView"]

    /// True when `cls` was compiled into the app rather than shipped by Apple.
    ///
    /// Deliberately "not Apple" rather than `== Bundle.main`: app code legitimately lives in embedded
    /// frameworks and dynamic SwiftPM products, whose screens are still the app's. A class with no
    /// bundle identifier at all (registered dynamically) is treated as the app's for the same reason.
    private static func isAppOwned(_ cls: AnyClass) -> Bool {
        guard let id = Bundle(for: cls).bundleIdentifier else { return true }
        return !id.hasPrefix("com.apple.")
    }

    private static let hostingPrefix = "UIHostingController<"

    /// Unwraps `UIHostingController<Root>` to the name a developer would recognise, or nil if
    /// `className` is not a hosting controller.
    ///
    /// Without this a SwiftUI screen reports nothing at all: `UIHostingController` is Apple's class,
    /// so the provenance check above rejects it, and the raw name (`UIHostingController<ProfileView>`)
    /// would be a poor event name anyway.
    ///
    /// Note the limit: this sees a hosting controller, not a SwiftUI navigation destination. It covers
    /// the hybrid app that pushes one hosting controller per screen. A pure-SwiftUI `NavigationStack`
    /// pushes destinations without creating new hosting controllers, so such an app reports only its
    /// root and should call ``KeewanoSDK/reportWindowOpen(_:)`` from `.onAppear` instead.
    private static func hostedViewName(_ className: String) -> String? {
        guard className.hasPrefix(hostingPrefix), className.hasSuffix(">") else { return nil }
        var inner = String(className.dropFirst(hostingPrefix.count).dropLast())

        // `ModifiedContent<Shop, _PaddingLayout>` is `Shop` wearing a decorator — the decorator is not
        // the screen. Modifiers nest (`.padding().environment(...)`), so unwrap repeatedly, bounded so
        // that no name can spin this loop.
        var unwrapped = 0
        while inner.hasPrefix("ModifiedContent<"), unwrapped < 8 {
            guard let root = firstGenericArgument(of: inner) else { break }
            inner = root
            unwrapped += 1
        }

        let name = baseName(inner)
        return name.isEmpty ? nil : name
    }

    /// The first generic argument of `Wrapper<A, B>` — `A` — respecting nesting so that
    /// `Wrapper<Inner<X, Y>, B>` yields `Inner<X, Y>`. nil when there is no generic argument list.
    private static func firstGenericArgument(of type: String) -> String? {
        guard let open = type.firstIndex(of: "<") else { return nil }
        let start = type.index(after: open)
        var depth = 0
        var i = start
        while i < type.endIndex {
            switch type[i] {
            case "<": depth += 1
            case ">" where depth == 0: return String(type[start..<i])
            case ">": depth -= 1
            case "," where depth == 0: return String(type[start..<i])
            default: break
            }
            i = type.index(after: i)
        }
        return nil
    }

    /// The leading type name with generic arguments and any module qualifier removed:
    /// `NavigationStack<NavigationPath, Shop>` -> `NavigationStack`, `MyApp.Shop` -> `Shop`.
    ///
    /// Dropping the arguments keeps the event low-cardinality: a name carrying its full generic
    /// signature would vary with every modifier an app adds, splitting one screen across many buckets.
    private static func baseName(_ type: String) -> String {
        let withoutGenerics = type.prefix { $0 != "<" }
        return withoutGenerics.split(separator: ".").last.map(String.init) ?? String(withoutGenerics)
    }
}

private extension UIViewController {
    @objc func keewano_viewDidAppear(_ animated: Bool) {
        KWindowTracker.reportOpen(self)
        keewano_viewDidAppear(animated)
    }

    @objc func keewano_viewDidDisappear(_ animated: Bool) {
        KWindowTracker.reportClose(self)
        keewano_viewDidDisappear(animated)
    }
}

#endif
