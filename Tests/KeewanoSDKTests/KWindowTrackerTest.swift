#if canImport(UIKit)

import SwiftUI
import UIKit
import XCTest

@testable import KeewanoSDK

// Screens named the way real apps name them — including the "UI" prefix that used to make them
// invisible. Defined here so `Bundle(for:)` sees a non-Apple bundle, exactly as in a host app.
private final class ShopViewController: UIViewController {}
private final class UIProfileViewController: UIViewController {}
private final class UISettingsController: UIViewController {}
private final class _InternalViewController: UIViewController {}

private struct ProfileView: View { var body: some View { Text("p") } }
/// An app subclass of a hosting controller — the app's own name should win over the hosted view's.
private final class CheckoutHostController: UIHostingController<ProfileView> {}

/// What `KWindowTracker` reports as a WINDOW_OPEN / WINDOW_CLOSE name.
///
/// The classification is tested against real controller instances rather than hand-written class
/// names, so it stays honest about what the runtime actually produces.
/// The whole class is `@MainActor`: `name(of:)` reads main-actor UIKit state, which is exactly the
/// isolation the swizzled appearance callbacks run under.
@MainActor
final class KWindowTrackerTest: XCTestCase {

    // MARK: - The app's own screens

    func testReportsTheAppsOwnViewControllers() {
        XCTAssertEqual("ShopViewController", KWindowTracker.name(of: ShopViewController()))
    }

    /// The regression this class exists for. The old filter dropped any class *named* like UIKit's,
    /// so an app screen called `UIProfileViewController` was silently never reported.
    func testReportsAppScreensWhoseNamesBeginWithUI() {
        XCTAssertEqual("UIProfileViewController", KWindowTracker.name(of: UIProfileViewController()))
        XCTAssertEqual("UISettingsController", KWindowTracker.name(of: UISettingsController()))
    }

    // MARK: - UIKit's own controllers

    func testIgnoresUIKitsOwnControllers() {
        for vc in [UIViewController(), UINavigationController(), UITabBarController(), UISplitViewController()]
            as [UIViewController]
        {
            XCTAssertNil(KWindowTracker.name(of: vc), String(describing: type(of: vc)))
        }
    }

    func testIgnoresUnderscorePrefixedClasses() {
        XCTAssertNil(KWindowTracker.name(of: _InternalViewController()))
    }

    // MARK: - SwiftUI

    /// A hosting controller belongs to Apple's bundle but is one of the app's screens, so it is
    /// matched ahead of the provenance check and named after the view it hosts.
    func testNamesASwiftUIScreenAfterItsRootView() {
        XCTAssertEqual("ProfileView", KWindowTracker.name(of: UIHostingController(rootView: ProfileView())))
    }

    /// Modifiers wrap the root view in `ModifiedContent`; the decorator is not the screen. Without
    /// unwrapping, `.padding()` alone would rename the screen.
    func testModifiersDoNotChangeTheScreenName() {
        let padded = UIHostingController(rootView: ProfileView().padding())
        let env = UIHostingController(rootView: ProfileView().environment(\.locale, .current))
        let both = UIHostingController(rootView: ProfileView().padding().environment(\.locale, .current))

        XCTAssertEqual("ProfileView", KWindowTracker.name(of: padded))
        XCTAssertEqual("ProfileView", KWindowTracker.name(of: env))
        XCTAssertEqual("ProfileView", KWindowTracker.name(of: both))
    }

    /// Generic arguments are dropped so one screen cannot split into many buckets. `NavigationStack`
    /// is the honest answer here: its first type argument is the path type, not a view.
    func testGenericContainersReportTheirBaseNameOnly() throws {
        guard #available(iOS 16, *) else { throw XCTSkip("NavigationStack needs iOS 16") }
        let stack = UIHostingController(rootView: NavigationStack { ProfileView() })
        XCTAssertEqual("NavigationStack", KWindowTracker.name(of: stack))
    }

    /// A type-erased root with nothing else to go on must report nothing. `AnyView` would otherwise
    /// become a single bucket collecting every unrelated erased screen in the app — worse than a gap,
    /// because it looks like a real screen.
    func testATypeErasedRootWithNoTitleReportsNothing() {
        XCTAssertNil(KWindowTracker.name(of: UIHostingController(rootView: AnyView(ProfileView()))))
    }

    /// ...but with a navigation title there is an identity to report.
    func testATypeErasedRootFallsBackToItsNavigationTitle() {
        let vc = UIHostingController(rootView: AnyView(ProfileView()))
        vc.navigationItem.title = "Checkout"
        XCTAssertEqual("Checkout", KWindowTracker.name(of: vc))
    }

    /// The title is display text; a code-derived type name is stable across locales, so it wins
    /// whenever one is available.
    func testAKnownRootTypeBeatsTheNavigationTitle() {
        let vc = UIHostingController(rootView: ProfileView())
        vc.navigationItem.title = "Perfil"  // localized display text
        XCTAssertEqual("ProfileView", KWindowTracker.name(of: vc))
    }

    /// A title with nothing in it must not become a screen name.
    ///
    /// Worth knowing why this is not just `isEmpty`: UIKit renders a whitespace-only title as
    /// “   ”, wrapping typographic quotes around the spaces — verified on a plain `UIViewController`,
    /// so it is UIKit's doing, not SwiftUI's. The value that arrives is therefore five characters long
    /// and would sail past an emptiness check into the data as a screen called “   ”.
    func testABlankNavigationTitleIsNotAName() {
        for blank in ["", "   ", " \t\n "] {
            let vc = UIHostingController(rootView: AnyView(ProfileView()))
            vc.navigationItem.title = blank
            XCTAssertNil(KWindowTracker.name(of: vc), "title \(blank.debugDescription)")
        }
    }

    /// ...but a title that merely *contains* quotes is a real name and must survive verbatim.
    func testAQuotedTitleIsReportedUnchanged() {
        let vc = UIHostingController(rootView: AnyView(ProfileView()))
        vc.navigationItem.title = "\u{201C}Deals\u{201D}"
        XCTAssertEqual("\u{201C}Deals\u{201D}", KWindowTracker.name(of: vc))
    }

    /// `disableSwiftUINavigationTracking` turns off exactly the title-derived path — the one that can
    /// produce locale-dependent names — and nothing else.
    func testDisablingSwiftUINavigationTrackingSuppressesOnlyTitleDerivedNames() {
        let previous = KWindowTracker.trackSwiftUINavigation
        KWindowTracker.trackSwiftUINavigation = false
        defer { KWindowTracker.trackSwiftUINavigation = previous }

        let erased = UIHostingController(rootView: AnyView(ProfileView()))
        erased.navigationItem.title = "Checkout"
        XCTAssertNil(KWindowTracker.name(of: erased), "title-derived name must be suppressed")

        // Everything with a stable name keeps reporting: UIKit screens and typed SwiftUI roots.
        XCTAssertEqual("ShopViewController", KWindowTracker.name(of: ShopViewController()))
        XCTAssertEqual("ProfileView", KWindowTracker.name(of: UIHostingController(rootView: ProfileView())))
    }

    // MARK: - Names are usable as analytics keys

    /// Whatever shape the root view has, the name must stay short and free of generic punctuation —
    /// otherwise it is neither readable in a report nor stable as a grouping key.
    func testEveryNameIsShortAndFreeOfGenericSyntax() throws {
        var hosts: [UIViewController] = [
            UIHostingController(rootView: ProfileView()),
            UIHostingController(rootView: ProfileView().padding()),
        ]
        // `NavigationStack` arrived in iOS 16; below that the other two shapes still get checked.
        if #available(iOS 16, *) {
            hosts.append(UIHostingController(rootView: NavigationStack { ProfileView() }))
        }
        for vc in hosts {
            let name = try XCTUnwrap(KWindowTracker.name(of: vc))
            XCTAssertFalse(name.contains("<"), name)
            XCTAssertFalse(name.contains("."), name)
            XCTAssertLessThan(name.count, 40, name)
        }
    }
}

#endif
