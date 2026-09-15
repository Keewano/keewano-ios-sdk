# Configuration reference

The SDK can be configured in two ways, which are equivalent:

- **Declaratively**, via keys in your app's `Info.plist` — the usual choice.
- **Programmatically**, by building a [`KeewanoConfig`](#keewanoconfig) and passing it to
  `KeewanoSDK.initialize(config:)`.

Either way, **`initialize` must still be called**: iOS has no supported hook that runs library code
before your app delegate, so unlike the Android SDK there is no auto-initialization. See
[Getting started, step 3](getting-started.md#3-initialize-the-sdk).

- [Info.plist keys](#infoplist-keys)
- [KeewanoConfig](#keewanoconfig)
- [Programmatic initialization](#programmatic-initialization)
- [Permissions](#permissions)
- [Endpoint override](#endpoint-override)
- [Test mode](#test-mode)

---

## Info.plist keys

Only `KeewanoAPIKey` is required; every flag defaults to the safe, fully-featured behavior, so a
minimal integration declares one key.

```xml
<key>KeewanoAPIKey</key>
<string>YOUR_KEEWANO_API_KEY</string>

<!-- All optional, shown with their defaults -->
<key>KeewanoRequireUserConsent</key>              <false/>
<key>KeewanoDisableButtonTracking</key>           <false/>
<key>KeewanoDisableViewControllerTracking</key>   <false/>
<key>KeewanoDisableSwiftUINavigationTracking</key><false/>
<key>KeewanoDisableConnectivityTracking</key>     <false/>
```

| Key | Type | Default | Meaning |
|---|---|---|---|
| `KeewanoAPIKey` | String | — (required) | Your Keewano project API key (a JWT). Absent or blank ⇒ the SDK stays inert. |
| `KeewanoRequireUserConsent` | Boolean | `NO` | Buffer locally and send nothing until [consent](privacy-and-consent.md) is recorded. |
| `KeewanoDisableButtonTracking` | Boolean | `NO` | Stop automatic control-tap capture. Not recommended. |
| `KeewanoDisableViewControllerTracking` | Boolean | `NO` | Stop automatic screen-transition events. Also turns off the SwiftUI part. |
| `KeewanoDisableSwiftUINavigationTracking` | Boolean | `NO` | Stop **only** the SwiftUI part of screen tracking. See [below](#why-swiftui-has-its-own-switch). |
| `KeewanoDisableConnectivityTracking` | Boolean | `NO` | Stop observing connectivity; no `INTERNET_CONNECTED` / `INTERNET_DISCONNECTED`. |
| `KeewanoEndpoint` | String | production ingress | Override the ingress URL. **Integration testing only** — see [Endpoint override](#endpoint-override). |
| `KeewanoProxyAuthBearer` | String | — | Bearer token for an authenticating proxy. Test environments only. |

### Why SwiftUI has its own switch

UIKit screens are named by their view-controller **class** — a code identifier, stable in every
locale. A SwiftUI `NavigationStack` destination is type-erased before it reaches its hosting
controller, so the only identity left is its `navigationTitle`, which is **display text and usually
localized**: the same screen then reports as `Checkout`, `Kasse` and `Caisse`.

Set `KeewanoDisableSwiftUINavigationTracking` in a multi-locale app and report those screens yourself
from `.onAppear` with a stable key. Automatic UIKit tracking keeps working, so a hybrid app does not
have to hand-instrument screens that were already reporting correctly. Doing both would
double-report.

## KeewanoConfig

The programmatic equivalent of the keys above. Every parameter has a default except `apiKey`, so
Swift's named arguments let you set only what you need.

```swift
public struct KeewanoConfig {
    public init(
        apiKey: String,                            // required
        requireUserConsent: Bool = false,
        disableButtonTracking: Bool = false,
        disableViewControllerTracking: Bool = false,
        disableSwiftUINavigationTracking: Bool = false,
        disableConnectivityTracking: Bool = false,
        endpoint: String = KeewanoConfig.defaultEndpoint,  // should not be set
        proxyAuthBearer: String? = nil                    // should not be set
    )
}
```

Each property maps one-to-one to the `Info.plist` key of the same name in the table above.

## Programmatic initialization

```swift
KeewanoSDK.initialize(
    config: KeewanoConfig(apiKey: "YOUR_KEEWANO_API_KEY", requireUserConsent: true)
)
```

`initialize` is idempotent — subsequent calls are ignored, and the first one wins — safe to call
**from any thread**, and never throws.

> **On thread safety.** `APP_LAUNCH` is always reported synchronously on the calling thread. The
> remaining launch facts come from `UIScreen` and `UIDevice`, which are main-actor isolated, so when
> `initialize` is called off the main thread those are gathered there and reported a moment later. The
> call never blocks waiting for the main thread.

There are two overloads. `initialize(bundle:customEvents:)` reads the configuration from a bundle's
`Info.plist` and **returns `false`** if no `KeewanoAPIKey` is present, so you can detect a missing
key. `initialize(config:customEvents:)` takes the configuration directly and returns nothing.

Both accept the [custom-event set](custom-events.md) as an optional second argument:

```swift
KeewanoSDK.initialize(customEvents: KeewanoCustomEvents.set)
```

## Permissions

**None.** The SDK requires no `Info.plist` usage descriptions and requests no permissions:

| Capability | How it works | Permission |
|---|---|---|
| Uploading batches | `URLSession` | None |
| Connectivity events | `NWPathMonitor` | None on iOS |
| Prior-session crash/hang reports | MetricKit | None |
| Screen and tap capture | UIKit method swizzling | None |

There is no advertising identifier, no `AppTrackingTransparency` prompt, and no location access —
see [Privacy & consent](privacy-and-consent.md#what-the-sdk-collects).

## Endpoint override

`KeewanoEndpoint` (or `KeewanoConfig.endpoint`) points the SDK at a different ingress. It is intended
for **integration testing against a staging ingress only** — leave it unset in production.

The value is validated and canonicalized. A rejected value logs an error and falls back to the
production default rather than refusing to start:

- It must parse as a URL **with a host**, and it must be **HTTPS**. The API key travels as a request
  header, so a plaintext endpoint would put a credential on the wire.
- A trailing slash is trimmed, so paths append cleanly.
- A **query or fragment is rejected**. The SDK appends `/in` and `/custom` to this string, so
  `…/data?token=abc` would become `…/data?token=abc/in` — a valid URL whose path is just `…/data`,
  silently posting to the wrong endpoint forever.

## Test mode

To keep your own testing out of production analytics, tag the install as a test user:

```swift
KeewanoSDK.markAsTestUser("qa-alice")
```

Keewano's AI then excludes this install from production metrics. The name is persisted, so it
survives relaunches until the app is reinstalled. See
[`markAsTestUser`](api-reference.md#markastestuser).
