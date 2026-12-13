#if canImport(UIKit)

import Foundation
import ObjectiveC
import UIKit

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
