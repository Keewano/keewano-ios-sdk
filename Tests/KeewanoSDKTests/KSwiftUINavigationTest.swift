#if canImport(UIKit)

import SwiftUI
import UIKit
import XCTest

@testable import KeewanoSDK

// `NavigationStack`, `NavigationPath` and `navigationDestination(for:)` arrived in iOS 16; the SDK
// supports iOS 15, so everything that touches them is gated and the test skips itself below that.
@available(iOS 16, *)
private final class NavModel: ObservableObject { @Published var path = NavigationPath() }
private struct Destination: View {
    let name: String
    var body: some View { Text(name).navigationTitle(name) }
}
@available(iOS 16, *)
private struct RootScreen: View {
    @ObservedObject var model: NavModel
    var body: some View {
        NavigationStack(path: $model.path) {
            Text("root")
                .navigationTitle("Home")
                .navigationDestination(for: String.self) { Destination(name: $0) }
        }
    }
}

/// Drives a real SwiftUI `NavigationStack` and asserts what the SDK actually puts on the wire.
///
/// This is the case unit-testing `name(of:)` cannot reach: SwiftUI builds a controller hierarchy of
/// its own (`UIHostingController` -> `UIKitNavigationController` -> one
/// `NavigationStackHostingController<AnyView>` per stack entry), and the question is which of those
/// produce events. Every destination shares the same type-erased class name, so the only thing
/// separating them is the navigation title.
///
/// It goes through `KeewanoSDK.initialize` rather than injecting a dispatcher, because that is now the
/// only path: the trackers report through the facade. That makes this a test of the real wiring —
/// initialize, install on the UI thread, swizzle, facade, dispatcher — at the cost of being
/// process-global, since initialization cannot be undone.
@MainActor
final class KSwiftUINavigationTest: XCTestCase {

    /// WINDOW_OPEN payloads appended since `baseline`.
    ///
    /// Walking the event stream needs to know each payload's shape, because the events are packed
    /// back to back with nothing to resynchronise on: `ts(4) | id(2) | payload`. Assuming every
    /// payload is a length-prefixed string desynchronises on the first one that is not — the
    /// connectivity monitor emits a payload-less INTERNET_CONNECTED at startup, which is exactly what
    /// sits at the head of this suffix.
    private func windowOpens(_ d: KEventDispatcher, since baseline: Int) -> [String] {
        let payloadless: Set<UInt16> = [
            KEvents.INTERNET_CONNECTED, KEvents.INTERNET_DISCONNECTED, KEvents.LOW_MEM_WARNING,
        ]
        let fourByte: Set<UInt16> = [KEvents.APP_RESUME, KEvents.APP_PAUSE, KEvents.SCREEN_RESOLUTION]

        let (bytes, _) = d._testSnapshotInBatch()
        guard bytes.count > baseline else { return [] }

        var names = [String]()
        var i = baseline
        while i + 6 <= bytes.count {
            i += 4  // timestamp
            let id = UInt16(bytes[i]) | (UInt16(bytes[i + 1]) << 8)
            i += 2

            if payloadless.contains(id) { continue }
            if fourByte.contains(id) { i += 4; continue }

            // Everything else here is a length-prefixed string. Lengths are LEB128, but every name in
            // this test is far under 128 bytes, so one byte is the whole prefix.
            guard i < bytes.count else { break }
            let length = Int(bytes[i])
            i += 1
            guard i + length <= bytes.count else { break }
            if id == KEvents.WINDOW_OPEN {
                // A slice of [UInt8], not Data; the rule's failable suggestion buys nothing here.
                // swiftlint:disable:next optional_data_string_conversion
                names.append(String(decoding: bytes[i..<(i + length)], as: UTF8.self))
            }
            i += length
        }
        return names
    }

    func testASwiftUIPushReportsTheDestination() throws {
        guard #available(iOS 16, *) else { throw XCTSkip("NavigationStack needs iOS 16") }

        // Port 9 (discard) is closed, so nothing this test buffers can leave the machine.
        KeewanoSDK.initialize(config: KeewanoConfig(apiKey: "test-key", endpoint: "https://127.0.0.1:9/in"))
        let d = try XCTUnwrap(KeewanoSDK._testDispatcher(), "initialize should have built a dispatcher")

        let baseline = d._testSnapshotInBatch().bytes.count

        let model = NavModel()
        let host = UIHostingController(rootView: RootScreen(model: model))
        let window = UIWindow(frame: UIScreen.main.bounds)
        window.rootViewController = host
        window.makeKeyAndVisible()
        RunLoop.main.run(until: Date().addingTimeInterval(0.6))

        // Two events for the root, both truthful: the outer host named by its root view type, then the
        // stack's first entry named by its title. They cannot be collapsed by checking for child
        // controllers — SwiftUI attaches those after `viewDidAppear` fires.
        XCTAssertEqual(["RootScreen", "Home"], windowOpens(d, since: baseline))

        model.path.append("Checkout")
        RunLoop.main.run(until: Date().addingTimeInterval(0.8))

        // The push is the case that used to be invisible: same class as the root, different title.
        XCTAssertEqual(["RootScreen", "Home", "Checkout"], windowOpens(d, since: baseline))
    }
}

#endif
