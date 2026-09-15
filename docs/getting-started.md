# Getting started

This guide takes you from an empty project to verified events flowing into Keewano. It should take
about five minutes.

- [1. Add the dependency](#1-add-the-dependency)
- [2. Configure your API key](#2-configure-your-api-key)
- [3. Initialize the SDK](#3-initialize-the-sdk)
- [4. Forward deep links](#4-forward-deep-links)
- [5. Run and verify](#5-run-and-verify)
- [6. Report your first event](#6-report-your-first-event)
- [Try the sample app](#try-the-sample-app)
- [Troubleshooting setup](#troubleshooting-setup)

Prerequisites: a Keewano project **API key** (a JWT issued in the Keewano console), an app targeting
**iOS 18** or later, and Xcode with Swift 6.

---

## 1. Add the dependency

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

The SDK has **no third-party dependencies** and links no frameworks you don't already have —
Foundation, UIKit, Network and MetricKit are all part of the system. Its Apple
[privacy manifest](privacy-and-consent.md#privacy-manifest) ships with it, so there is nothing to add
on your side.

## 2. Configure your API key

Add your key to the app's `Info.plist`:

```xml
<key>KeewanoAPIKey</key>
<string>YOUR_KEEWANO_API_KEY</string>
```

That is the only required setting. Every other option has a safe, fully-featured default — see the
[Configuration reference](configuration.md) for the full list.

> **Prefer to configure in code** (to fetch the key remotely, say)? Skip the `Info.plist` key and
> pass a [`KeewanoConfig`](configuration.md#keewanoconfig) to `initialize` instead.

## 3. Initialize the SDK

Unlike the Android SDK, iOS **cannot** start itself: the platform offers no supported hook that runs
library code before your app delegate from a pure-Swift package. So one call is required, as early as
possible:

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

SwiftUI app with no delegate? Call it from your `App`'s initializer:

```swift
@main
struct MyApp: App {
    init() { KeewanoSDK.initialize() }
    var body: some Scene { WindowGroup { RootView() } }
}
```

`initialize` is idempotent, may be called **from any thread**, and never throws — a failure inside it
disables the SDK and logs, rather than propagating into your app.

## 4. Forward deep links

**This is the one automatic event you can silently lose.** Deep links are delivered to *your* app
delegate, which the SDK cannot observe without swizzling it — so if you don't forward them, no
`DEEP_LINK_ACTIVATED` event is ever reported:

```swift
func application(_ app: UIApplication, open url: URL,
                 options: [UIApplication.OpenURLOptionsKey: Any] = [:]) -> Bool {
    KeewanoSDK.reportDeepLink(url.absoluteString)
    return true
}
```

Using scenes, do the same in `scene(_:openURLContexts:)`; for universal links, in `scene(_:continue:)`
or `application(_:continue:restorationHandler:)`.

## 5. Run and verify

Build and run, then watch the unified log:

```bash
xcrun simctl spawn booted log stream --predicate 'subsystem == "com.keewano.sdk"'
```

A healthy first launch is **quiet** — the SDK logs only warnings and errors, so no output means it
started cleanly. To confirm positively that data is being produced, look at what landed on disk:

```bash
xcrun simctl get_app_container booted com.your.bundleid data
```

Then inspect `Library/Application Support/keewano/` — you should see `Keewano_Ids` and, once a batch
has been cut, `batches/*.kwub` files. Batches are written to disk **before** being uploaded, so they
survive process death and offline periods; they disappear as uploads succeed. Event contents never
appear in the log, only in your Keewano console.

Seeing `SDK not initialized; event dropped` or `No API key was provided`? See
[Troubleshooting setup](#troubleshooting-setup).

## 6. Report your first event

Every reporting call is a static method on `KeewanoSDK`, is safe to call from **any thread**, and
never throws — invalid arguments are dropped with a logged warning rather than raised. Calls made
before initialization finishes are dropped with a warning too, not crashed.

```swift
import KeewanoSDK

// Associate your own user id with this install (assign once, after the user logs in).
KeewanoSDK.setUserId(UInt64(1_234_567_890))

// A progression milestone.
KeewanoSDK.reportOnboardingMilestone("finished_tutorial")
```

From here, the [API reference](api-reference.md) documents every reporting method — monetization,
virtual economy, progression, A/B tests — with its validation rules and examples. A large amount is
already captured with no code from you: see [Automatic tracking](automatic-tracking.md).

For **game- or app-specific events** beyond the built-in set, use the
[codegen](https://github.com/Keewano/keewano-codegen): you declare your events once and get typed
`KeewanoSDK.reportEnemyKilled("orc")`-style methods generated into your project. See
[Custom events](custom-events.md) for the workflow, and the
[codegen README](https://github.com/Keewano/keewano-codegen#readme) for the tool itself.

---

## Try the sample app

The repository ships a runnable sample app that exercises the public API with a button per event
type, including the deep-link forwarding above. It consumes the SDK as a local Swift package, so it
always builds against the working copy:

```bash
open Sample/KeewanoSample.xcodeproj
```

Or from the command line:

```bash
xcodebuild -project Sample/KeewanoSample.xcodeproj -scheme KeewanoSample -destination 'platform=iOS Simulator,name=iPhone 17' build
```

Put a real API key in `Sample/KeewanoSample/Info.plist` before running — with a placeholder the SDK
still collects and stores events, but uploads are rejected. Deep links can be triggered with:

```bash
xcrun simctl openurl booted keewano-sample://demo
```

## Troubleshooting setup

| Symptom | Likely cause | Fix |
|---|---|---|
| `No 'KeewanoAPIKey' entry found in Info.plist; skipping initialization.` | The key is missing, so `initialize()` found nothing to start with. | Add the key (step 2), or call `initialize(config:)` with a `KeewanoConfig`. |
| `No API key was provided; the SDK will not start.` | The key is present but blank, or a blank `apiKey` was passed in code. | Set the real value. A no-op SDK is deliberate here — an empty key would upload forever and deliver nothing. |
| `SDK not initialized; event dropped` on every call | `initialize` was never called, or it declined to start. | iOS has no auto-init — see step 3. Early calls are safe but dropped. |
| No `DEEP_LINK_ACTIVATED` events, everything else fine | Deep links are not forwarded. | See step 4; this cannot be captured automatically. |
| Key is set but nothing arrives | `KeewanoEndpoint` was overridden to something unreachable. | Remove the override; see [Endpoint override](configuration.md#endpoint-override). |
| No crash reports from the simulator | Expected. | Prior-session crashes come from MetricKit, which **only produces payloads on a real device**. |

A failure inside initialization **disables the SDK and logs** rather than propagating — an analytics
SDK must never be able to crash its host — so a misconfiguration shows up as no data, never as an app
crash. `KeewanoSDK.installId()` returns `nil` whenever the SDK did not start, which is a quick
programmatic health check.
