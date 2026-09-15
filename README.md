# Keewano iOS SDK

Native iOS analytics for the Keewano platform. Performance-first: a compact binary wire format,
double-buffered batching, durable offline-first storage, and a background upload thread with no
third-party dependencies.

**Requirements:** iOS 18+ · Swift 6.0 · Xcode

## Documentation

| Guide | What's in it |
|---|---|
| **[Getting started](docs/getting-started.md)** | Install, configure your key, initialize, run and verify — in about five minutes. |
| **[Configuration reference](docs/configuration.md)** | Every `Info.plist` key and `KeewanoConfig` option, permissions, endpoint, test mode. |
| **[API reference](docs/api-reference.md)** | Every reporting method, its validation rules, and examples; the `Item` and `AdType` value types. |
| **[Automatic tracking](docs/automatic-tracking.md)** | What the SDK captures with no code from you, and how to turn pieces off. |
| **[Privacy & consent](docs/privacy-and-consent.md)** | The GDPR/CCPA consent model, withdrawal, and the shipped privacy manifest. |
| **[Custom events](docs/custom-events.md)** | Adding your own app-specific events with the codegen. |

New here? Start with **[Getting started](docs/getting-started.md)**.

## Install

### Swift Package Manager

In Xcode: **File > Add Package Dependencies…**, enter the repository URL, and add the `KeewanoSDK`
library to your app target. Or in a `Package.swift`:

```swift
dependencies: [
    .package(url: "https://github.com/keewano/keewano-ios-sdk.git", from: "1.0.0"),
],
targets: [
    .target(name: "YourApp", dependencies: [.product(name: "KeewanoSDK", package: "keewano-ios-sdk")]),
]
```

### CocoaPods

```ruby
pod 'KeewanoSDK', '~> 1.0'
```

## Privacy manifest

The SDK ships `PrivacyInfo.xcprivacy`, declaring the data it collects (product interaction, purchase
history, crash and performance diagnostics, user id — all for analytics, none for tracking) and its
two required-reason API uses: system boot time `35F9.1` for the flush timer, and file timestamp
`C617.1` for the pending-batch disk accounting. SwiftPM and CocoaPods both carry it automatically, so
there is nothing to add on your side. Your app's own manifest still needs to cover what *your* code
collects.

## Configure

Add your project API key to the app's `Info.plist`:

| Key | Type | Purpose |
|---|---|---|
| `KeewanoAPIKey` | String | **Required.** Your Keewano project API key (JWT). |
| `KeewanoRequireUserConsent` | Boolean | Buffer data locally until consent is granted (GDPR/CCPA). Default `NO`. |
| `KeewanoDisableButtonTracking` | Boolean | Turn off automatic control-tap capture. Not recommended. |
| `KeewanoDisableViewControllerTracking` | Boolean | Turn off automatic screen-transition events. |
| `KeewanoDisableSwiftUINavigationTracking` | Boolean | Turn off just the SwiftUI part of screen tracking. SwiftUI navigation destinations are type-erased, so they can only be named by `navigationTitle` — display text that is usually localized. Set this in a multi-locale app and report those screens yourself; UIKit tracking keeps working. |
| `KeewanoDisableConnectivityTracking` | Boolean | Turn off automatic INTERNET_CONNECTED / INTERNET_DISCONNECTED events. |
| `KeewanoEndpoint` | String | Override the ingress URL. Integration testing only. |
| `KeewanoProxyAuthBearer` | String | Bearer token for an authenticating proxy. Test environments only. |

## Initialize

Call `initialize()` once, as early as possible:

```swift
import KeewanoSDK

func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
) -> Bool {
    KeewanoSDK.initialize()   // reads KeewanoAPIKey from Info.plist
    return true
}
```

Or configure in code instead of `Info.plist`:

```swift
KeewanoSDK.initialize(config: KeewanoConfig(apiKey: "your-api-key", requireUserConsent: true))
```

Every reporting method is safe to call from any thread, and safe to call before initialization
finishes — early calls are dropped with a warning rather than crashing your app.

> iOS provides no supported hook that runs library code before your app delegate, so this one call is
> required. Configuration still lives in `Info.plist`.

## ⚠️ One call you must not skip: deep links

Deep links are the **only** automatic event the SDK cannot capture on its own: they are delivered to
*your* app delegate, which the SDK cannot observe without swizzling it. **If you don't forward them,
no `DEEP_LINK_ACTIVATED` event is ever reported.**

```swift
func application(_ app: UIApplication, open url: URL,
                 options: [UIApplication.OpenURLOptionsKey: Any] = [:]) -> Bool {
    KeewanoSDK.reportDeepLink(url.absoluteString)
    return true
}
```

Using scenes? Do the same in `scene(_:openURLContexts:)`, and for universal links in
`scene(_:continue:)` / `application(_:continue:restorationHandler:)`.

## Captured automatically

No code needed for any of these:

- App launch details — version, device, OS, RAM, screen resolution, system language
- Foreground / background transitions
- Screen transitions (`UIViewController` appear/disappear)
- Control taps — named by `accessibilityIdentifier`, then `accessibilityLabel`, then button title.
  **Set `accessibilityIdentifier` on your controls** so these arrive readable instead of `UIButton`.
- Connectivity changes, memory warnings
- Uncaught Objective-C exceptions, plus crashes and hangs from previous launches via MetricKit
  (real devices only — the simulator does not generate MetricKit payloads)

## Reporting

```swift
// Monetization — call only after server-side validation
KeewanoSDK.reportInAppPurchase("com.example.gems_100", priceUsdCents: 499)
KeewanoSDK.reportInAppPurchase("com.example.gems_100", localizedPrice: 4.99, currencyCode: "EUR")
KeewanoSDK.reportInAppPurchaseItemsGranted("com.example.gems_100", items: [Item("gems", 100)])

KeewanoSDK.reportAdOffered("level_complete", adType: .rewarded)
KeewanoSDK.reportAdRevenue("level_complete", revenueUsdCents: 2)
KeewanoSDK.reportAdItemsGranted("level_complete", items: [Item("coins", 50)])

KeewanoSDK.reportSubscriptionRevenue("gold_monthly", revenueUsdCents: 999)

// Economy
KeewanoSDK.reportItemsExchange("shop", from: [Item("coins", 100)], to: [Item("sword", 1)])
KeewanoSDK.reportItemsReset("save_load", items: [Item("coins", 500)])

// Progression & experimentation
KeewanoSDK.reportOnboardingMilestone("finished_tutorial_step_1")
KeewanoSDK.reportABTestGroupAssignment("new_shop_layout", group: "B")
KeewanoSDK.reportInstallCampaign("summer_promo")
KeewanoSDK.reportGameLanguage("Spanish")

// UI (in addition to what is captured automatically)
KeewanoSDK.reportButtonClick("buy_gems")
KeewanoSDK.reportWindowOpen("ShopPopup")
KeewanoSDK.reportWindowClose("ShopPopup")

// Identity — assign once
KeewanoSDK.setUserId(UInt64(1_234_567_890))
KeewanoSDK.setUserId("3f2504e0-4f89-11d3-9a0c-0305e82c3301")
let install = KeewanoSDK.installId()

// Diagnostics
KeewanoSDK.logError("checkout failed: timeout")
```

### Custom events

Events specific to your app are generated by the
[Keewano custom-events codegen](https://github.com/Keewano/keewano-codegen), which writes a file
into **your** repository (it is not part of the SDK, so it survives SDK upgrades). Add that file to
your target and pass the set at startup:

```swift
KeewanoSDK.initialize(customEvents: KeewanoCustomEvents.set)
```

Then call the generated reporters like any other SDK method:

```swift
KeewanoSDK.reportEnemyKilled("orc")
KeewanoSDK.reportEnterMainLevel(7)
```

`KeewanoCodegen` exists only for those generated wrappers to call — you should never use it directly.
See [Custom events](docs/custom-events.md) for the full workflow.

### Consent (GDPR / CCPA)

With `KeewanoRequireUserConsent` enabled, events are buffered on disk and nothing is uploaded until:

```swift
KeewanoSDK.setUserConsent(true)    // false discards buffered data and stops collection
```

### Veteran users

For players who existed before you integrated the SDK, so they aren't counted as new installs. Takes
effect once per installation, and the date must be in the past:

```swift
KeewanoSDK.reportUserRegisteredBeforeSDKIntegration(originalRegistrationDate)
```

### QA builds

Keeps a device's data out of production analytics:

```swift
KeewanoSDK.markAsTestUser("qa-alice")
```

## Sample app

`Sample/KeewanoSample.xcodeproj` is a runnable iOS app exercising the API surface, including the
deep-link forwarding above. It consumes the SDK as a local Swift package, so it always builds against
the working copy. Open it in Xcode, or:

```bash
xcodebuild -project Sample/KeewanoSample.xcodeproj -scheme KeewanoSample -destination 'platform=iOS Simulator,name=iPhone 17' build
```

Put a real API key in `Sample/KeewanoSample/Info.plist` before running — with the placeholder key the
SDK still collects and stores events, but uploads are rejected. Deep links can be triggered with:

```bash
xcrun simctl openurl booted keewano-sample://demo
```

To inspect what the SDK actually recorded, read the batches out of the app's container:

```bash
xcrun simctl get_app_container booted com.keewano.sample data
```

`Library/Application Support/keewano/batches/*.kwub` holds the pending batches; they stay on disk
until an upload succeeds.

## Building the SDK

```bash
swift build    # builds the module
swift test     # runs the regression suite (needs full Xcode for XCTest)
xcodebuild -scheme KeewanoSDK -destination 'platform=iOS Simulator,name=iPhone 17' test # runs tests on simulator
```

The [documentation](#documentation) above covers the public API, configuration and custom events.

## License

Apache 2.0 — see [LICENSE.md](LICENSE.md).
