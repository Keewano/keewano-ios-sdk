# API reference

Every public entry point is a `static` member of `KeewanoSDK`. Three properties hold for all of them:

- **Safe from any thread.** No call needs to be marshalled to the main queue.
- **Never throws, never traps.** Invalid arguments are dropped with a logged warning; an analytics
  SDK must not be able to crash its host.
- **Safe before initialization.** Calls made too early are dropped with a warning, not crashed.

- [Validation & drop rules](#validation--drop-rules)
- [Initialization](#initialization)
- [Identity](#identity)
- [Privacy & consent](#privacy--consent)
- [UI events](#ui-events)
- [Monetization — in-app purchases](#monetization--in-app-purchases)
- [Monetization — ads](#monetization--ads)
- [Monetization — subscriptions](#monetization--subscriptions)
- [Virtual economy](#virtual-economy)
- [Acquisition, progression & experimentation](#acquisition-progression--experimentation)
- [Diagnostics & testing](#diagnostics--testing)
- [Custom events](#custom-events)
- [Value types](#value-types)

---

## Validation & drop rules

Reporting methods validate at the boundary so a bad value never lands on the wire silently. The rules
below are referenced throughout the reference.

| Rule | Applies to | Behavior |
|---|---|---|
| **Non-blank name** | every label/name string (button, window, product, placement, package, location, campaign, language, milestone, currency code, test/tester name) | Empty or whitespace-only ⇒ the whole event is **dropped**. |
| **Name length ≤ 256** | the same label/name strings | Longer values are **truncated** to 256 characters, not dropped. |
| **Unsigned integer (`uint32`)** | US-cent amounts, item counts | Must be `0 … 4,294,967,295`. Negative or larger ⇒ **dropped** (never wrapped). |
| **Localized amount (float)** | `localizedPrice` / `localizedRevenue` | Must be finite and `≥ 0`. `NaN`, `Infinity` or negative ⇒ **dropped**. |
| **Item list** | every `[Item]` | Each `uniqItemName` non-blank and ≤ 256 chars, each `count` a valid `uint32`; otherwise the whole event is dropped. At most **512** items per event — a longer list drops the event rather than being truncated. |
| **Item name is not truncated** | `Item.uniqItemName` | Unlike a label, an over-long item name **drops** the event: the name is an identifier keying the item in your economy, so a clipped one is a corrupted key. |
| **Error message** | `logError` | Non-blank; truncated to **8,192** characters (traces are worth keeping over dropping). |
| **Deep link** | `reportDeepLink` | Non-blank; gets the full **8,192**-character budget rather than the 256-char label cap, because a URL is content, not a label. |
| **A/B group** | `reportABTestGroupAssignment` | Must be a single character that fits in **one byte** (code point `0…255`). A multi-scalar grapheme (`"e"` + combining accent, a flag, an emoji) or a scalar above 255 ⇒ **dropped**. |

Dropped events are logged to the `com.keewano.sdk` subsystem with the offending parameter named:

```bash
xcrun simctl spawn booted log stream --predicate 'subsystem == "com.keewano.sdk"'
```

App-supplied values appear only in `%{private}@` messages, so they are redacted in collected logs
while the public message still says what happened.

---

## Initialization

### initialize

```swift
@discardableResult
static func initialize(bundle: Bundle = .main, customEvents: KeewanoCustomEventSet? = nil) -> Bool
static func initialize(config: KeewanoConfig, customEvents: KeewanoCustomEventSet? = nil)
```

Starts the SDK. **Required** — iOS offers no hook that runs library code before your app delegate, so
there is no auto-initialization. Idempotent, callable from any thread, never throws.

The first overload reads configuration from a bundle's `Info.plist` and returns `false` if no
`KeewanoAPIKey` is present. The second takes configuration directly. Both accept the
[custom-event set](custom-events.md).

See [Getting started](getting-started.md#3-initialize-the-sdk) and the
[Configuration reference](configuration.md).

## Identity

### installId

```swift
static func installId() -> String?
```

The anonymous per-install identifier, minted on first launch and stable until the app is reinstalled.
Returns `nil` if the SDK did not start — a quick programmatic health check.

### setUserId

```swift
static func setUserId(_ uid: UInt64)
static func setUserId(_ uid: String)   // a UUID string
```

Associates *your* user id with this install. Assign **once**, after login. The `String` overload
expects a UUID; a malformed one is dropped with a warning rather than crashing.

## Privacy & consent

### setUserConsent

```swift
static func setUserConsent(_ consentGiven: Bool)
```

Records the user's decision. `true` flushes the buffer and keeps collecting; `false` discards
buffered data on disk and in memory, and stops uploading. Honored from any state, including after a
prior `true`. See [Privacy & consent](privacy-and-consent.md).

### reportUserRegisteredBeforeSDKIntegration

```swift
static func reportUserRegisteredBeforeSDKIntegration(_ originalRegistrationTime: Date)
```

For players who existed before you integrated the SDK, so they aren't counted as new installs. Takes
effect **once per installation**, and the date must be in the past; a future date is dropped.

## UI events

### reportButtonClick / reportWindowOpen / reportWindowClose

```swift
static func reportButtonClick(_ buttonName: String)
static func reportWindowOpen(_ windowName: String)
static func reportWindowClose(_ windowName: String)
```

Manual equivalents of the automatic capture. You only need these for UI the platform hooks can't
observe — a SpriteKit/Metal scene, a custom gesture surface, or a SwiftUI screen whose automatic name
you'd rather replace. See [Automatic tracking](automatic-tracking.md).

### reportDeepLink

```swift
static func reportDeepLink(_ url: String)
```

**Must be called by you.** Deep links reach your app or scene delegate, which the SDK cannot observe;
without this call no `DEEP_LINK_ACTIVATED` event is ever reported. See
[Getting started, step 4](getting-started.md#4-forward-deep-links).

## Monetization — in-app purchases

> Call these **only after server-side validation**. Reporting an unvalidated purchase puts revenue in
> your analytics that may never have existed.

### reportInAppPurchase

```swift
static func reportInAppPurchase(_ productName: String, priceUsdCents: Int64)
static func reportInAppPurchase(_ productName: String, localizedPrice: Float, currencyCode: String)
```

Use the cents overload when you have a USD figure; use the localized overload to report in the
currency the user paid, with an ISO 4217 code.

```swift
KeewanoSDK.reportInAppPurchase("com.example.gems_100", priceUsdCents: 499)
KeewanoSDK.reportInAppPurchase("com.example.gems_100", localizedPrice: 4.99, currencyCode: "EUR")
```

### reportInAppPurchaseItemsGranted

```swift
static func reportInAppPurchaseItemsGranted(_ productName: String, items: [Item] = [])
```

What the purchase actually granted, so the economy side balances against the revenue side.

```swift
KeewanoSDK.reportInAppPurchaseItemsGranted("com.example.gems_100", items: [Item("gems", 100)])
```

## Monetization — ads

### reportAdOffered

```swift
static func reportAdOffered(_ placement: String, adType: AdType)
```

An ad opportunity was shown or offered. Pair with `reportAdRevenue` to measure fill and yield per
placement. See [`AdType`](#adtype).

### reportAdRevenue

```swift
static func reportAdRevenue(_ placement: String, revenueUsdCents: Int64)
static func reportAdRevenue(_ placement: String, localizedRevenue: Float, currencyCode: String)
```

### reportAdItemsGranted

```swift
static func reportAdItemsGranted(_ placement: String, items: [Item] = [])
```

Rewards granted for watching — the reward side of a rewarded ad.

## Monetization — subscriptions

### reportSubscriptionRevenue

```swift
static func reportSubscriptionRevenue(_ packageName: String, revenueUsdCents: Int64)
static func reportSubscriptionRevenue(_ packageName: String, localizedRevenue: Float, currencyCode: String)
```

Report each billing period you are paid for, not the initial signup only.

### reportSubscriptionItemsGranted

```swift
static func reportSubscriptionItemsGranted(_ packageName: String, items: [Item] = [])
```

## Virtual economy

### reportItemsExchange

```swift
static func reportItemsExchange(_ exchangeLocation: String, from: [Item] = [], to: [Item] = [])
```

Any trade of value for value — a shop purchase, a crafting recipe, a currency conversion.
`exchangeLocation` names *where* it happened, which is what makes sink/source analysis possible.

```swift
KeewanoSDK.reportItemsExchange("shop", from: [Item("coins", 100)], to: [Item("sword", 1)])
```

Either side may be empty: a pure sink (`to` empty) or a pure grant (`from` empty).

### reportItemsReset

```swift
static func reportItemsReset(_ location: String, items: [Item] = [])
```

Sets balances to a known state rather than describing a delta — a save-game load, a server
reconciliation, a debug grant. Use this instead of a fake exchange, so the analyst doesn't read it as
player behavior.

## Acquisition, progression & experimentation

### reportInstallCampaign

```swift
static func reportInstallCampaign(_ campaignName: String)
```

The acquisition campaign this install came from, as your attribution provider reports it.

### reportGameLanguage

```swift
static func reportGameLanguage(_ language: String)
```

The language the **game** is being played in, which is not necessarily the device language reported
automatically as `SYSTEM_LANG`.

### reportOnboardingMilestone

```swift
static func reportOnboardingMilestone(_ milestoneName: String)
```

A step in the FTUE funnel. Repeats are numbered automatically across launches — `"tutorial"`, then
`"tutorial (#2)"` — so a re-run is distinguishable from the first attempt without you tracking it.

### reportABTestGroupAssignment

```swift
static func reportABTestGroupAssignment(_ testName: String, group: Character)
```

Assigns the user to a group. `group` must fit in **one byte** — an ASCII letter or digit is the usual
choice — because the backend reads exactly one byte for this field:

```swift
KeewanoSDK.reportABTestGroupAssignment("new_shop_layout", group: "B")
```

Anything wider is refused rather than written: a multi-byte group would shift the read position and
garble every event after it in the batch, corrupting the whole upload instead of one event.

## Diagnostics & testing

### logError

```swift
static func logError(_ message: String)
```

A technical error worth surfacing alongside behavior. Uncaught exceptions and prior-session crashes
are captured automatically — see [Automatic tracking](automatic-tracking.md) — so use this for errors
your own code handles: a failed checkout, a bad server response.

### markAsTestUser

```swift
static func markAsTestUser(_ testerName: String)
```

Tags this install as a test user so Keewano excludes it from production metrics. Persisted, so it
survives relaunches until reinstall.

## Custom events

Events specific to your app are generated by the
[Keewano codegen](https://github.com/Keewano/keewano-codegen) into your own project and called like
built-in methods:

```swift
KeewanoSDK.reportEnemyKilled("orc")
```

See [Custom events](custom-events.md). `KeewanoCodegen` is public only so generated wrappers can call
it — never use it directly.

## Value types

### Item

```swift
public struct Item: Equatable {
    public let uniqItemName: String
    public let count: Int64
    public init(_ uniqItemName: String, _ count: Int64 = 1)
}
```

One line of an economy event. `uniqItemName` is an **identifier**, so keep it stable across releases
and don't localize it; `count` must be a valid `uint32`. See the
[item list rules](#validation--drop-rules).

```swift
Item("coins", 100)
Item("sword")        // count defaults to 1
```

### AdType

```swift
public enum AdType: Int, CaseIterable {
    case rewarded = 1
    case interstitial = 2
    case banner = 3
    case playable = 4
    case offerwall = 5
}
```

The raw values are part of the backend contract and never change.
