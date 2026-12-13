// swift-tools-version:6.0
import PackageDescription

let package = Package(
    name: "KeewanoSDK",
    platforms: [
        .iOS("15.0"),
        // macOS is not a shipping target — it is how we build and unit-test the core off-device.
        // Pinned to the iOS floor's contemporary (macOS 12 ↔ iOS 15) on purpose: it keeps the compiler
        // rejecting any API newer than the iOS deployment target when building off-device, which is how
        // the post-Linux availability bugs were caught. **Keep these two in step** — pinning macOS
        // higher than the iOS contemporary silently disables that check.
        .macOS("12.0"),
    ],
    products: [
        .library(name: "KeewanoSDK", targets: ["KeewanoSDK"]),
    ],
    targets: [
        // One module, two layers:
        //
        //   Sources/KeewanoSDK/           the public API facade + the UIKit platform layer
        //   Sources/KeewanoSDK/Internal/  the engine (wire format, batching, storage, networking)
        //
        // Keeping it in one module means the platform layer reaches the engine through `internal`
        // access, so nothing but the facade has to become `public`. Every file that touches UIKit is
        // wrapped in `#if canImport(UIKit)`, so the package still compiles as a core-only module on
        // macOS, which is what `swift test` exercises. Note what that does *not* cover: `Platform/` is
        // not compiled there, so it is only ever type-checked by an iOS build.
        .target(
            name: "KeewanoSDK",
            path: "Sources/KeewanoSDK",
            // Apple's privacy manifest. `.copy` rather than `.process`: the file must reach the app
            // verbatim and at a predictable location for App Store Connect to find it. Declaring it
            // here is what gets it into SwiftPM consumers at all — the podspec carries its own copy
            // rule, and both are needed.
            resources: [.copy("PrivacyInfo.xcprivacy")]
        ),
        .testTarget(
            name: "KeewanoSDKTests",
            dependencies: ["KeewanoSDK"],
            path: "Tests/KeewanoSDKTests"
        ),
    ]
)
