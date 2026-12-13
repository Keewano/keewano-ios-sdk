---
name: keewano-ios-sdk
description: >-
  Use when working with the Keewano iOS SDK (`KeewanoSDK` Swift package / CocoaPod, `import KeewanoSDK`) — integrating it, auditing instrumentation, adding event reporting, configuring consent, tracking purchases/ads/subscriptions/items/windows/screens/custom events.
  Activates on `import KeewanoSDK`, calls to `KeewanoSDK.initialize` / `KeewanoSDK.report*`, `KeewanoConfig`, `Item(...)`, `AdType`, `KeewanoCustomEvents`, `KeewanoCustomEvents.Generated.swift`, or `Keewano*` keys in Info.plist.
  Use it even when the user only says "add analytics" in a UIKit or SwiftUI iOS app that already depends on KeewanoSDK.
  Teaches Claude to act as a proactive integration partner: survey the codebase, find gaps, propose small parameter-light events whose stream reads like a player-behavior story.
---

# Keewano iOS SDK — Integration Guide

Native iOS analytics (iOS 15+, Swift 6, no third-party dependencies). Auto-tracks a lot after a single `initialize()` — screens, control taps, lifecycle, connectivity, crashes — persists batches to disk before upload, ships on a background thread. Your job: leave an event stream that **tells the story** of what the player did, so an AI agent or analyst reading it later can reconstruct the journey from events alone.

For exact signatures: read `Sources/KeewanoSDK/KeewanoSDK.swift` (SwiftPM checkout under `SourcePackages/checkouts/keewano-ios-sdk/` or `.build/checkouts/`; CocoaPods under `Pods/KeewanoSDK/`). Full docs: <https://docs.keewano.com/sdks/ios-sdk>. This skill covers what the signatures can't — which moments to report, what to name them, how the stream should read, and the iOS-specific traps.

---

## Mental model

Keewano is **not** Firebase / Amplitude / GameAnalytics. Those require each event to carry its own context as metadata. Keewano works the opposite way: **events are small and parameter-light; the backend reconstructs context from the temporal sequence.** You don't tag the "Buy" tap with `window: "shop"` — `ShopViewController` appeared earlier; Keewano joins them on the timeline. **The history is the context.**

Sessions, funnels, balances, retention, churn — all reconstructed from the raw stream. Reporting is thread-safe and off the main thread's critical path. Fire events liberally.

- **Each action is its own event.** A level: enter → reset moves → 3× move-spent → win-reward. Five events, not one summary.
- **Don't pre-aggregate.** No `reportLevelStats`, no `reportSessionSummary`. Backend computes.
- **Don't bundle unrelated transactions.** One `reportItemsExchange` = one transaction.
- **Custom events are moments, not summaries.** `reportEnemyKilled("Dragon")` ✓. A combat summary carrying kills/damage/time ✗ (and impossible anyway — custom events carry one value).
- **State is derived, not sent.** Send deltas, not snapshots.

In doubt? Discrete action = discrete event.

---

## The stream is a story

Good:

```
button_click     "OpenShop"
window_open      "ShopViewController"            (auto)
button_click     "BuyCrystalPack"
items_exchange   loc="shop_purchase"   from=[coins 500]   to=[crystals 100]
button_click     "CloseShop"
window_close     "ShopViewController"            (auto)
window_open      "LevelViewController"           (auto)
custom_event     LevelStart(5)
items_exchange   loc="level_entry"     from=[life 1]
items_reset      loc="level_start"     [moves 5]
items_exchange   loc="level_move"      from=[moves 1]     (×3)
items_exchange   loc="level_win"       to=[coins 200, xp 50]
custom_event     LevelWon(5)
```

Bad:

```
button_click     "UIButton"
window_open      "Checkout"   /   "Kasse"   /   "Caisse"
button_click     "Spielen"
window_open      "Level 5"
custom_event     Result(1200)
```

Same data, no story — class-name fallbacks, one screen under three localized names, and a new window name per level.

### Naming

- **Action names, not widget names.** `"OpenShop"` ✓, `"button3"` ✗.
- **Consistent vocabulary.** `"shop"` everywhere; not `"shop"` here and `"store"` there.
- **Same item = same name.** `"coins"` always; never `"coins"` / `"Coins"` / `"Gold Coins"`. `Item.uniqItemName` is an identifier: stable across releases, never localized, never truncated (an over-256 name **drops** the event).
- **Specific over generic.** `reportPlayerDied("fall")` vs `reportPlayerDied("starvation")`.
- **One casing convention**, applied consistently. Match what the codebase already uses; in a fresh integration default to `snake_case` for locations/items/milestones (the SDK's own docs do) and `PascalCase` for custom-event names (Swift method names become `reportPascalCase`).
- **No interpolated strings in report calls.** `"level_\(n)_move"`, `"buy_" + sku`, `String(format: "enemy_%@_killed", type)` create one unique string per value — fragments aggregation. Keep the string stable; put the variable into a custom event value (`reportLevelStart(5)`, `reportEnemyKilled("Dragon")`).
- **Never localize a label.** No `NSLocalizedString` / `String(localized:)` / `Text("…")` content as an event name.
- **No personal data in any label.** Every string is a label you choose; never put emails, names, or user ids in them.
- **256-char truncation.** Every short label is truncated to 256 chars (not dropped). Put the distinguishing part first. `logError` and deep links keep 8,192.

### Auto-tracked names come from your code — fix them at the source

Screen and tap names are read automatically, so **the code is the analytics name**:

| What | Name source | Fallback / trap |
|---|---|---|
| Control taps (`UIControl` actions, via swizzled `UIApplication.sendAction`) | `accessibilityIdentifier` → `accessibilityLabel` → button title | Class name — arrives as `UIButton`, useless |
| UIKit screens | the `UIViewController` subclass name (`ShopViewController`) | UIKit containers (`UINavigationController`, `UITabBarController`) and `_`-private classes are skipped |
| SwiftUI screen in a hosting controller | the root view's type (`ProfileView`); `.padding()` etc. don't change it | — |
| Pure-SwiftUI `NavigationStack` destination | its **`navigationTitle`** — display text, usually localized | Silent when there's no title |

Implications to flag in audits:
- **Controls without `accessibilityIdentifier`** report as `UIButton` / `UISwitch`. Add a stable identifier with an action name (`button.accessibilityIdentifier = "BuyCrystalPack"`; SwiftUI: `.accessibilityIdentifier("BuyCrystalPack")`). Do **not** rely on `accessibilityLabel` or the title — they're localized, so one tap becomes one name per language. The identifier wins over both, so adding it is safe.
- **Localized `navigationTitle`s** make one SwiftUI screen report as `Checkout` / `Kasse` / `Caisse`. In a multi-locale app set `KeewanoDisableSwiftUINavigationTracking` and report those screens yourself from `.onAppear` with a stable key. UIKit tracking keeps working. Don't do both — it double-reports.
- **Renaming a view-controller class renames the event** and splits history. Prefer reporting a stable name manually for a screen you're about to rename.
- **Pure-SwiftUI `NavigationStack` destinations** are auto-reported by `navigationTitle` only — a destination with no title is silent. Add `reportWindowOpen` / `reportWindowClose` from `.onAppear` / `.onDisappear` for the **untitled** ones (see [Windows and screens](#windows-and-screens)). Titled ones are already reported: keep the auto name, or (multi-locale) set `KeewanoDisableSwiftUINavigationTracking` and report every destination manually — never both.
- **A `viewDidAppear` override that doesn't call `super`** is never reported (the swizzle is reached through `super`). Flag it.
- A pure-SwiftUI root reports **twice** (outer hosting controller by type, then the stack's first entry by title). Both names are truthful; don't "fix" it by filtering.

### Scopes: openers + closers bracket what happens inside

Most gameplay happens *inside* something — screen, modal, level, encounter, ad, purchase. Every scope needs both endpoints. (Tutorials work differently — see below.)

| Scope | Opener | Closer |
|---|---|---|
| Session, app foreground/background | auto `APP_RESUME` | auto `APP_PAUSE` |
| UIKit / hosted-SwiftUI screen, modal VC | auto `WINDOW_OPEN` (`viewDidAppear`) | auto `WINDOW_CLOSE` (`viewDidDisappear`) |
| Untitled SwiftUI destination (every destination once SwiftUI navigation tracking is off), `.sheet`/overlay with no VC of its own, SpriteKit/Metal in-game panel | `reportWindowOpen(name)` | `reportWindowClose(name)` — same name |
| Level / mission | custom `LevelStart(id)` | custom `LevelWon` / `LevelLost` / `LevelQuit` |
| Encounter / quest | custom opener | custom outcome event |
| Ad opportunity | `reportAdOffered` | `reportAdRevenue` (+ `reportAdItemsGranted`) or implicit decline |
| IAP | `reportInAppPurchase` | `reportInAppPurchaseItemsGranted` (may span time) |
| Subscription | `reportSubscriptionRevenue` | next renewal / expiry |

- **Outcome = which closer fires**, not a parameter on one closer.
- **Match opener and closer by ID.** `reportLevelStart(5)` closes with `reportLevelWon(5)`; `reportWindowOpen("ShopPopup")` with `reportWindowClose("ShopPopup")`; same `productName`, `placement`, `packageName` on both ends.
- **Repetitions are auto-counted.** No `attempt`, `visitCount`, `timesOpened` values.
- **One-sided scopes** (opener without closer) are the most common audit finding. On iOS the typical cause is a manual `reportWindowOpen` in `.onAppear` with no matching `.onDisappear`, or a sheet dismissed by swipe-down that skips the "Close" button handler. Propose the closer at the lifecycle hook (`.onDisappear`, `viewDidDisappear`, `onDismiss:`), not the button, so every dismissal path is covered.

**Tutorials are not scopes.** `reportOnboardingMilestone(name)` is a milestone sequence; the funnel is built across the player base. Completion is just another milestone (`"tutorial_complete"`), not a closer. **Repeats are sent verbatim** — the SDK does not number or dedupe them, so firing a milestone on every launch (or on every `.onAppear` / `viewDidAppear`) sends it again each time and pollutes the funnel. Fire each once, at the moment it's first reached, guarded by your own "already shown" flag.

---

## Your role

You're sitting with a developer integrating Keewano. Default to **proactively finding instrumentation gaps and proposing concrete edits** — not waiting for API questions.

On first contact, or any open-ended ask:

1. **Identify the setup** from `Package.swift` / `Package.resolved` / `Podfile` / the `.xcodeproj`: SwiftPM vs CocoaPods, UIKit vs SwiftUI vs SpriteKit/Metal game, `@UIApplicationMain` vs `@main App`, scenes or not.
2. **Survey** using the [audit playbook](#integration-audit-playbook). Find subsystems present in code but absent from the stream — especially **initialization, deep-link forwarding, SwiftUI screens and sheets, and unlabeled controls**.
3. **Open with what's missing**, prioritized. Order: init & deep links → screen/control naming → IAP → FTUE → economy → custom events.
4. **Cite `File.swift:line`.** Show the diff. Offer to apply.
5. **Read the stream back in your head.** Could a stranger follow it? If not: more events, better names.
6. **Flag anti-patterns** in existing code.
7. **Ask for context** the code can't tell you ("is the receipt validated on your backend?", "which screens are UIKit vs SwiftUI?", "which locales do you ship?").
8. **Lean toward more events.** They're cheap.
9. **Check the SDK version.** `KeewanoVersion.string` in the checkout (also `K-SDK: iOS/x.y.z`), the resolved version in `Package.resolved` / `Podfile.lock`, vs the latest tag at <https://github.com/Keewano/keewano-ios-sdk/releases/latest>. If newer, offer to upgrade.

Stance: small, additive edits. Suggest one, get feedback, iterate.

---

## Setup

### Install

SwiftPM (Xcode: **File ▸ Add Package Dependencies…**, add the `KeewanoSDK` library to the app target) or:

```swift
.package(url: "https://github.com/keewano/keewano-ios-sdk.git", from: "1.1.0"),
// target: .product(name: "KeewanoSDK", package: "keewano-ios-sdk")
```

CocoaPods: `pod 'KeewanoSDK', :git => 'https://github.com/keewano/keewano-ios-sdk.git', :tag => '1.1.0'`. Both carry the SDK's privacy manifest automatically; nothing to add. Your **own** `PrivacyInfo.xcprivacy` still has to cover what your code collects. Requires **iOS 15+ / Swift 6 / Xcode**.

### Configure

`Info.plist` is the usual home. Only the key is required:

| Key | Type | Meaning |
|---|---|---|
| `KeewanoAPIKey` | String | **Required.** Absent or blank ⇒ SDK stays inert. |
| `KeewanoRequireUserConsent` | Bool (default NO) | Buffer on disk, send nothing until consent recorded. |
| `KeewanoDisableButtonTracking` | Bool | Stop automatic control-tap capture. Not recommended. |
| `KeewanoDisableViewControllerTracking` | Bool | Stop all automatic screen events (UIKit **and** SwiftUI). |
| `KeewanoDisableSwiftUINavigationTracking` | Bool | Stop only the SwiftUI navigation-title naming. |
| `KeewanoDisableConnectivityTracking` | Bool | Stop `INTERNET_CONNECTED/DISCONNECTED`. |
| `KeewanoEndpoint`, `KeewanoProxyAuthBearer` | String | Integration testing only. |

Or in code (fetch the key remotely, per-config keys): `KeewanoSDK.initialize(config: KeewanoConfig(apiKey:…, requireUserConsent:…))`. Each `Info.plist` key maps one-to-one to a `KeewanoConfig` parameter.

Source the key per build configuration — see [Isolating test traffic](#isolating-test-traffic). Never hardcode both dev and prod keys in committed source.

### Initialize — **required**, iOS cannot start itself

```swift
// UIKit
func application(_ application: UIApplication,
                 didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?) -> Bool {
    KeewanoSDK.initialize(customEvents: KeewanoCustomEvents.set)   // reads KeewanoAPIKey from Info.plist
    return true
}

// SwiftUI
@main struct MyApp: App {
    init() { KeewanoSDK.initialize(customEvents: KeewanoCustomEvents.set) }
    var body: some Scene { WindowGroup { RootView() } }
}
```

- `initialize` is **idempotent** (first call wins), callable from any thread, and **never throws** — a failure disables the SDK and logs. Call it **as early as possible**: reports made before it has run are **dropped with a warning**.
- **`customEvents:` must be in that first call** — a later `initialize` is ignored, and without the set generated custom events are silently dropped (built-ins keep working).
- `initialize(bundle:customEvents:)` returns `false` when `KeewanoAPIKey` is missing — check it in a debug assert if you rely on Info.plist.
- **Health check:** `KeewanoSDK.installId()` returns the install GUID, or `nil` if the SDK didn't start.
- Do **not** put `initialize` in a view's `onAppear`, a `ViewModel.init`, or a lazily-created singleton — it may run late or not at all.
- All reporting methods are **static on `KeewanoSDK`**, safe from any thread (no main-actor hop needed), and never throw or trap. Don't wrap them in `Task { @MainActor … }`.
- Silent failure is the norm: invalid arguments are **dropped with a log on the `com.keewano.sdk` subsystem**, not raised. When "an event doesn't show up", check the log first:
  ```bash
  xcrun simctl spawn booted log stream --predicate 'subsystem == "com.keewano.sdk"'
  ```
  A healthy first launch is quiet. App-supplied values appear only in `%{private}@` messages.

### Forward deep links — the one automatic event you can silently lose

The SDK can't observe your delegate without swizzling it, so **if you don't forward deep links, `DEEP_LINK_ACTIVATED` is never reported** and nothing warns you:

```swift
func application(_ app: UIApplication, open url: URL,
                 options: [UIApplication.OpenURLOptionsKey: Any] = [:]) -> Bool {
    KeewanoSDK.reportDeepLink(url.absoluteString)
    return true
}
```

Scenes: `scene(_:openURLContexts:)`. Universal links: `scene(_:continue:)` / `application(_:continue:restorationHandler:)` (use `userActivity.webpageURL`). SwiftUI: `.onOpenURL { KeewanoSDK.reportDeepLink($0.absoluteString) }` and `.onContinueUserActivity(NSUserActivityTypeBrowsingWeb)`. Make sure the call is in the **delegate actually in use** (scene vs app delegate) and **every** entry path (cold launch, warm, universal link). Links may contain tokens — strip secrets/query values you wouldn't want in analytics before forwarding.

---

## Hard rules

1. **Never report IAP / ad / subscription revenue from an unvalidated StoreKit callback.** `Transaction.updates` / `purchase()` success / `SKPaymentTransactionObserver` are **not** validation. Validate the receipt / JWS server-side first. Preferred: report from the backend (server-authoritative revenue) right after validation. Acceptable: report on the device only after the backend confirms. (This SDK is device-only; if there is a backend, use its server/Node/Python Keewano SDK for money events.)
2. **Report each revenue event from exactly one place.** Device *and* server reporting the same purchase double-counts revenue.
3. **`setUserId` once per install**, with a real id (`UInt64` or a valid UUID string), as soon as the player is known. Malformed strings are dropped with a warning.
4. **Don't disable automatic tracking** (`KeewanoDisable*`) without a real reason. If one control is missed, set its `accessibilityIdentifier` or report manually.
5. **Isolate test traffic** with separate dev and prod projects (different API keys per build configuration). `markAsTestUser` is for people hitting the **prod** project — see [Isolating test traffic](#isolating-test-traffic).
6. **Same name = same thing, everywhere** — device, server, and across platforms (Android, Unity, web) sharing a Keewano project.
7. **Don't set `KeewanoEndpoint` / `KeewanoProxyAuthBearer` in release builds.** Endpoint must be HTTPS with a host, no query/fragment; a rejected value falls back to production with a logged error.
8. **No manual swizzling or delegate hacks** to "help" the SDK — it already swizzles `UIViewController.viewDidAppear/Disappear` and `UIApplication.sendAction`; stacking more is how screens/taps get lost.

---

## Automatic — don't manually re-report

Launch burst (once per session, at `initialize`): `APP_LAUNCH` (`CFBundleShortVersionString`), platform `"iOS"`, device type (`"Apple iPhone15,3"`), OS, RAM, screen resolution, system language (English display name). Values that can't be determined are omitted, not zeroed. `COUNTRY` is **not** reported — and there's currently no public method for it.

Runtime: foreground/background (`APP_RESUME/PAUSE`, which define sessions; backgrounding flushes to disk), view-controller appear/disappear (→ window open/close), `UIControl` taps, connectivity (`NWPathMonitor`, no permission), memory warnings, uncaught Objective-C exceptions (chained to the previous handler, persisted synchronously), and **prior-session crashes / hangs / OOM / resource exceptions via MetricKit** on a later launch (real devices only; the simulator never produces payloads; delivery is the OS's schedule, at most ~daily).

Uncaught-exception and MetricKit reporting have no off switch. Don't re-report these. Use `logError` for errors **you** catch and handle.

Not automatic: **deep links** (forward them), screens in pure-SwiftUI navigation, controls without an `accessibilityIdentifier` (captured but badly named), taps in SpriteKit/Metal/custom gesture surfaces (not `UIControl`s), and everything in the domain sections below.

---

## Patterns by domain

### IAP
- Pair `reportInAppPurchase` + `reportInAppPurchaseItemsGranted`. Same `productName` (the App Store product id, stable across versions).
- Price: `priceUsdCents:` (`Int64`, a `uint32` range) **or** `localizedPrice:` + `currencyCode:` (ISO 4217; `Float`). Pick one shape project-wide.
- **`reportInAppPurchaseItemsGranted` is not substitutable** by `reportItemsExchange` with a location like `"iap_grant"`. Only the granted API carries `productName`, which links items to revenue.
- Grants may be split over time (monthly pack: purchase once, grant daily).
- Report **after** the transaction is validated and **before/independent of** `transaction.finish()` — don't skip the report because `finish()` threw, and don't re-report a transaction replayed from `Transaction.updates` on the next launch (dedupe by transaction id).

### Subscriptions
- `reportSubscriptionRevenue` on **every** charge (initial, trial→paid, each renewal) — not the signup only. Same `packageName` always. Renewals happen while the app is closed, so the natural home is the backend (App Store Server Notifications); if device-side, reconcile at launch from `Transaction.currentEntitlements` / `Transaction.all` and dedupe by transaction id.
- Perks per cycle → `reportSubscriptionItemsGranted`.

### Ads
- Scope: `reportAdOffered(placement, adType:)` → `reportAdRevenue` → `reportAdItemsGranted`. Same `placement` across all three.
- `AdType`: `.rewarded` (1), `.interstitial`, `.banner`, `.playable`, `.offerwall` (5) — raw values are backend contract.
- **Ad impression revenue is often sub-cent.** `revenueUsdCents` is an integer — `0.5` cents can't be represented. Use `reportAdRevenue(placement, localizedRevenue: 0.005, currencyCode: "USD")`. (The mediation SDK's paid-event callback — AppLovin MAX, AdMob `paidEventHandler`, ironSource impression data — is the place to report.)
- Missing close = declined / failed. Valid story — don't fake.
- **`reportAdItemsGranted` is not substitutable** by `reportItemsExchange` — it carries the `placement` that links items to ad revenue.

### Items & virtual economy

**An "item" is anything countable that can be given to or taken from the player**: currencies (coins, gems), objects (sword, skin), stats (xp, score), depletable resources (life, energy, stamina, health, hunger), action counters (moves).

- `Item("coins", 100)`; `count` defaults to 1, must be a valid `uint32` (`0…4,294,967,295`) — negative or larger drops the **whole event**. At most **512** items per event (a longer list drops the event, not truncated). Subtraction-derived counts (`cost - balance`) can go negative: clamp or guard.
- `reportItemsExchange(location, from:, to:)` = one transaction. Pure gain or loss → leave the missing side empty (`[]` default).
- `reportItemsReset(location, items:)` **sets** the balance (save-game load, server reconciliation, support correction, debug grant). Not a delta; don't fake it with an exchange.
- **`location` describes WHY, not direction.** `"gems_earned"` / `"gems_spent"` is redundant with `from`/`to`. Use the cause: `"level_win_reward"`, `"shop_purchase"`, `"booster_use"`, `"daily_bonus"`, `"energy_regen"`.
- **The reason must come from the caller.** A helper like `addGems(_:)` or a store/reducer action `gemsAdded(n)` can't know why. Either add a `reason` parameter and report inside the helper, or report at the call site. Never hardcode a generic location in the helper.
  ```swift
  func addGems(_ n: Int64, reason: String) {
      gems += n
      KeewanoSDK.reportItemsExchange(reason, to: [Item("gems", n)])
  }
  ```
- **IAP / ad / subscription grants never go through `reportItemsExchange`.** Use the matching `*ItemsGranted` call.
- Server-authoritative economies: report from the service that mutates the balance, not from the client's optimistic UI.
- Examples beyond currencies: drink potion → `reportItemsExchange("drink_potion", from: [Item("potion")], to: [Item("health", 50)])`; hunger tick → `from: [Item("hunger")]`; energy regen → `to: [Item("energy", 5)]`.
- Rapid UI-driven mutations (stepper, slider, drag) → report on commit, not per tick.

### Custom events

Workflow (`@keewano/codegen`, build-time only — run with `npx`, or `npm i -D @keewano/codegen` to pin the version; needs Node 20+):

```bash
npx @keewano/codegen add LevelStart --type uint
npx @keewano/codegen add LevelWon   --type uint
npx @keewano/codegen add ScoreDelta           --type int     # Int (int32 range)
npx @keewano/codegen add DifficultyMultiplier --type float   # Float
npx @keewano/codegen --target swift --code Sources/App
```

- Writes `KeewanoCustomEvents.Generated.swift` into **your app target** (commit it, or run codegen from an Xcode build phase). Add it to the target; it never lives inside the SDK.
- Pass `KeewanoCustomEvents.set` to `initialize(customEvents:)` **in the first call**; then call `KeewanoSDK.reportLevelStart(5)` like any built-in.
- **One typed value per event**: none, signed int (`Int` in the wrapper), unsigned int (`Int64` in the wrapper), `Bool`, `Float`, `String`, or a point (`Int, Int`). Need three values → probably three events.
- `int` and `float` take a signed or fractional value: `KeewanoSDK.reportScoreDelta(-5)`, `KeewanoSDK.reportDifficultyMultiplier(1.25)`. The `int` wrapper takes `Int`; a value outside the `int32` range is dropped with a log.
- **Append only.** Ids are `2500 + position`. Never reorder or delete from the middle; never hand-edit the generated file — it's overwritten in full each run.
- Numeric payloads are **range-checked, not clamped**: out-of-range signed or unsigned, blank string, `NaN`/infinite float → event dropped with a logged warning. The wrapper takes wide types on purpose so a bad value is dropped instead of trapping; don't pre-narrow with `Int32(x)` / `UInt32(x)` / `UInt16(x)` at the call site — those *do* trap.
- `KeewanoCodegen` is public only for the generated wrappers — never call it directly. Wire ids are internal; never surface them in UI/logs/docs.
- If the same events are reported from Android/web/backend, keep **one** shared definitions file; the set's identity is a hash over it, so drifting copies register as two schemas.

### Tutorials
- `reportOnboardingMilestone(name)` for the first-time experience. Fire once, when first reached — not from `viewDidAppear` / `.onAppear` / `body` without a persisted guard (see [Scopes](#scopes-openers--closers-bracket-what-happens-inside): repeats are sent again, verbatim).
- Later feature tutorials: a custom event `TutorialFeatureMilestone` with a `String` value.

### Identity, consent, existing players
- `setUserId(UInt64)` / `setUserId("uuid-string")` at login, **once**.
- Consent: `KeewanoRequireUserConsent` (or `requireUserConsent:` in config) + `setUserConsent(Bool)`. Default is **off** — no gating, data uploads immediately. With it on, data buffers to disk (≤ 50 MB cap) and nothing leaves until the user answers; `false` deletes the buffer on disk and in memory and stops collection, from any state; the choice persists. Flipping the requirement to on in a later release moves never-asked installs to *pending*; an actual decision always wins. Wire the opt-out toggle directly. Note: the SDK reads **no IDFA / `identifierForVendor`** and shows **no ATT prompt** — don't add one for Keewano.
- Shipped game with an existing player base → `reportUserRegisteredBeforeSDKIntegration(date)` once (one-shot per install; **past** dates only; safe to call every launch).

### Errors
- Uncaught Obj-C exceptions and prior-session crashes are auto-captured. `logError(message)` for errors you catch and handle (failed checkout, bad server response, save failure). Don't re-log ones you rethrow. Don't put tokens/PII in the message. Swift `fatalError`/traps are covered by MetricKit on the next launch, not by `logError`.

### Attribution & language
- `reportInstallCampaign(name)` as soon as attribution resolves (AppsFlyer / Adjust / Branch / SKAdNetwork callback).
- `reportGameLanguage(language)` at start and whenever the in-game language changes — it's the *game's* language, distinct from the device language already in the launch burst.

### A/B testing
- `reportABTestGroupAssignment(testName, group:)` the moment the group is known. `group` is a `Character` that must fit **one byte** (scalar ≤ 255) — a letter or digit. `"variant-b"` won't compile as a `Character`; an emoji, flag, or combining sequence is dropped. Map variants to `"A"`, `"B"`, `"C"`.

---

## Windows and screens

- **UIKit:** every `UIViewController` is already a window (auto, by class name) — including presented modals and pushed screens. **Don't add manual `reportWindowOpen` for them** (double-reports). Make sure class names are stable, descriptive, and not generic (`ViewController`, `DetailViewController` reused for ten different things → rename or report a stable manual name).
- **SwiftUI in `UIHostingController`:** auto, named by root view type.
- **Pure-SwiftUI `NavigationStack` destinations:** auto, named by `navigationTitle` — silent without one, and localized in a multi-locale app (see [Auto-tracked names](#auto-tracked-names-come-from-your-code--fix-them-at-the-source)).
- **Manual windows** are for what the hooks can't see: untitled SwiftUI destinations (or all of them, with `KeewanoDisableSwiftUINavigationTracking` set) and sheets, SpriteKit/Metal/SceneKit in-game panels, custom overlays and popups drawn in a view, drawers.

Reusable pattern for SwiftUI — every dismissal path (back swipe, swipe-down, programmatic) closes the window:

```swift
struct AnalyticsWindow: ViewModifier {
    let name: String
    func body(content: Content) -> some View {
        content
            .onAppear { KeewanoSDK.reportWindowOpen(name) }
            .onDisappear { KeewanoSDK.reportWindowClose(name) }
    }
}
extension View {
    func analyticsWindow(_ name: String) -> some View { modifier(AnalyticsWindow(name: name)) }
}

// usage
ShopView().analyticsWindow("shop")
```

Caveats: `.onAppear` can fire again when a screen returns from a pushed child, or when a tab re-selects, and `.onDisappear` fires for covering sheets — if the stream shows window flapping, scope the modifier to the real container, not a row. For sheets, attach it **inside** the sheet content.

Place integration helpers in the app's own folder with neutral names (`Analytics/AnalyticsWindow.swift`), not `Keewano*.swift` — that namespace belongs to the SDK, and errors in it get blamed on the SDK. (The codegen's `KeewanoCustomEvents.Generated.swift` is the one exception: generated, not hand-written.) Consider a thin `Analytics` enum/wrapper around `KeewanoSDK` so call sites are one-liners and the vocabulary lives in one place.

Non-`UIControl` interactions (SpriteKit nodes, Metal hit tests, `UITapGestureRecognizer`, SwiftUI `Button` in custom styles that bypass `sendAction`, `onTapGesture`): `KeewanoSDK.reportButtonClick("ActionName")` — action verb, not widget name — in the handler that performs the action. Check first whether the tap is already captured (a SwiftUI `Button` backed by a `UIControl` often is; `.onTapGesture` never is) to avoid duplicates.

---

## Isolating test traffic

1. **Two Keewano projects, two API keys.** Debug/TestFlight-internal builds use the dev project key; App Store builds the prod key. Pick the key per build configuration — e.g. an `.xcconfig` value (`KEEWANO_API_KEY = …`) interpolated into `Info.plist` as `$(KEEWANO_API_KEY)`, or `#if DEBUG` choosing between two keys with `KeewanoSDK.initialize(config:)`. Don't commit the prod key into a Debug-config path, or vice versa.
2. **`markAsTestUser(name)`** for people on the **prod** project who shouldn't count — internal team on App Store/TestFlight production builds, QA on release builds, support. Persisted until the app is reinstalled.

Don't stack `markAsTestUser` on Debug builds that already go to the dev project — it hides them from the dev dashboard.

Delivery is batched: on a quiet test app the first events can take a while to leave; batches are written to disk first and survive process death. To inspect what was recorded:

```bash
xcrun simctl get_app_container booted <bundle.id> data
# → Library/Application Support/keewano/batches/*.kwub  (pending batches; deleted after a successful upload)
```

With a placeholder API key the SDK still collects and stores, but uploads are rejected.

---

## Integration audit playbook

Grep these patterns, open the matched files, propose edits.

| Subsystem | Patterns | Suggest |
|---|---|---|
| **Init** | `KeewanoSDK.initialize`; absent; inside `onAppear`/lazy singleton; multiple sites | One call in `didFinishLaunching` / `App.init`, with `customEvents:` |
| **Info.plist / keys** | `KeewanoAPIKey`, `$(…)` build settings, hardcoded key literals | Env/xcconfig-driven key per configuration; dev/prod split |
| **Deep links** | `open url:`, `openURLContexts`, `onOpenURL`, `continue userActivity`, `NSUserActivity` | `reportDeepLink(url.absoluteString)` in each path |
| **Control names** | `UIButton`/`UIControl`/`Button(` with no `accessibilityIdentifier`; localized `setTitle`; icon-only buttons | `accessibilityIdentifier` with a stable action name |
| **Generic VC names** | `class ViewController`, `DetailViewController` reused, VCs about to be renamed | Rename, or report a stable name manually |
| **SwiftUI navigation** | `NavigationStack`, `navigationDestination`, `.navigationTitle(` with localized strings, `TabView` | `reportWindowOpen/Close` via `.analyticsWindow`; consider `KeewanoDisableSwiftUINavigationTracking` in multi-locale apps |
| **Modals / overlays** | `.sheet(`, `.fullScreenCover(`, `.popover(`, `.alert(`, custom overlay views, `present(…animated:)` of non-VC UI | Manual window events for anything the VC hook can't see (sheet content of pure SwiftUI) |
| **Canvas / custom input** | `SKScene`, `SKNode` touches, `MTKView`, `SCNView`, `UITapGestureRecognizer`, `.onTapGesture` | `reportButtonClick("action")` at the action handler |
| **Dynamic names** | string interpolation / concatenation / `String(format:)` inside `KeewanoSDK.report*`; `NSLocalizedString` as a label | Stable literal; variable → custom event value |
| **IAP** | `import StoreKit`, `Product.purchase`, `Transaction.updates`, `SKPaymentTransactionObserver`, `RevenueCat`, `finish()` | Report after server validation; pair with `…ItemsGranted`; dedupe by transaction id |
| **Subscriptions** | `Transaction.currentEntitlements`, `subscription`, `entitlement`, `renew`, `premium`, `vip` | `reportSubscriptionRevenue` per charge + `…ItemsGranted`; prefer backend notifications |
| **Ads** | `GADRewardedAd`, `AppLovinSDK`/`MAX`, `IronSource`, `onPaidEvent`/`paidEventHandler`, `ImpressionData` | `AdOffered` → `AdRevenue` (localized `USD` decimal) → `AdItemsGranted` |
| **Tutorial / FTUE** | `tutorial`, `onboarding`, `firstLaunch`, `hasSeen*`, `UserDefaults` flags | `reportOnboardingMilestone` once per step, guarded |
| **Levels / progression** | `level`, `stage`, `mission`, win/lose handlers, scene transitions | `LevelStart(id)` + `LevelWon` / `LevelLost` / `LevelQuit`; economy inside |
| **Economy** | `addCoins`, `spendGems`, `@Published var coins`, reducers/stores mutating currency, energy timers, XP | `reportItemsExchange` with a causal `location`; `reportItemsReset` for snapshots |
| **Identity** | login, Sign in with Apple, auth providers, `user.id` | `setUserId` once, after login |
| **Existing players** | stored `createdAt` / signup date | `reportUserRegisteredBeforeSDKIntegration` |
| **Attribution / language** | AppsFlyer/Adjust/Branch/SKAN callbacks, in-app language switch | `reportInstallCampaign`, `reportGameLanguage` |
| **A/B tests** | remote config, feature flags, experiment SDKs | `reportABTestGroupAssignment` with a one-char group |
| **Handled errors** | `catch {}` that swallows, `Result.failure` handled silently | `logError` |
| **Consent** | ATT/consent dialogs, GDPR banners, settings toggles | `KeewanoRequireUserConsent` + `setUserConsent`; opt-out wired to `false` |
| **Privacy manifest** | the app's own `PrivacyInfo.xcprivacy` | SDK's manifest ships automatically; app's own must cover the app |

### Custom events worth defining

- **Scope pairs** (both endpoints): `LevelStart` + `LevelWon` / `LevelLost` / `LevelQuit`; `EncounterStart` + outcome; `QuestStarted` + completion/abandonment.
- **Feature tutorial milestones**: `Tutorial<Feature>Milestone` with a `String` value.
- **Single moments**: `EnemyKilled(type)`, `BossDefeated(name)`, `BoosterUsed(type)`, `CharacterSelected(name)`, `DifficultyChosen(level)`, `FriendInvited`, `GuildJoined`.

One value, always.

### Order for a fresh integration

1. Add the package; key from build settings; dev/prod project split. Decide the consent requirement now: the default uploads immediately, so if the app needs consent set `KeewanoRequireUserConsent` (or `requireUserConsent: true`) before the first `initialize` and wire the decision to `setUserConsent`.
2. `initialize` at launch (with the custom-event set when there is one); confirm `installId()` is non-nil.
3. Forward deep links in every delegate/scene path.
4. `setUserId` at login; veterans → `reportUserRegisteredBeforeSDKIntegration`.
5. Run a session against the dev project; confirm events land (and the log subsystem is quiet).
6. Fix names: `accessibilityIdentifier` on controls, generic VC names, SwiftUI navigation titles.
7. Manual windows for untitled SwiftUI destinations, sheets and in-game panels.
8. IAP — highest revenue signal; decide device vs server reporting.
9. FTUE milestones.
10. Virtual economy.
11. Ads + subscriptions if applicable.
12. Custom events via codegen.
13. Attribution, language, A/B tests.
14. Run a session, read the stream. Does it tell a story?

---

## Anti-patterns to flag

- **No `KeewanoSDK.initialize` call** (iOS has no auto-init), or it runs late / from a lazy path. Nothing is collected.
- **`initialize` without `customEvents:`** while generated `report…` methods are called (events dropped), or the set added in a second call (ignored).
- **Deep links not forwarded** — no `DEEP_LINK_ACTIVATED`, no warning.
- **Controls without `accessibilityIdentifier`** (arrive as `UIButton`), or names that fall back to localized titles/labels.
- **Localized SwiftUI `navigationTitle`s** driving screen names in a multi-locale app.
- **Manual `reportWindowOpen` for UIKit view controllers** the SDK already reports (double events).
- **`reportWindowOpen` without a closer** at the lifecycle hook (`.onDisappear`, `viewDidDisappear`, `onDismiss`), or a closer only on the "Close" button.
- **Dynamic ids in names** (`"level_\(n)"`, `"buy_" + sku`) or `NSLocalizedString` results as names.
- **Mismatched IDs in a scope pair** (`"shop"` vs `"store"`, `LevelStart(5)` vs `LevelWon(7)`).
- **Direction in item-exchange locations** (`"gems_earned"`, `"life_spent"`).
- **Generic economy helpers with a hardcoded location** and no caller-supplied reason.
- **`reportItemsExchange` used for IAP / ad / subscription grants.**
- **`reportItemsReset` used as a delta.**
- **Revenue reported from a StoreKit callback without server validation**, or from both device and server, or re-reported for a replayed transaction.
- **Subscription revenue reported only at signup**, not each renewal.
- **`revenueUsdCents` for ad impressions** (sub-cent revenue lost).
- **Negative / > uint32 counts or amounts** (whole event silently dropped), an `Item` list over 512 entries, or a localized / over-long item name.
- **Pre-narrowing custom-event numbers** (`UInt32(x)`, `UInt16(x)`) — traps on out-of-range instead of dropping.
- **Manual repetition counters** in custom event values.
- **Pre-aggregated summary custom events.**
- **Onboarding milestones fired on every launch / `.onAppear`** without a persisted guard — every repeat is another identical milestone event.
- **Reordered or middle-deleted entries in the codegen definitions**, a hand-edited `KeewanoCustomEvents.Generated.swift`, or the generated file left out of the target.
- **A/B `group` that isn't a single one-byte character.**
- **`setUserId` with different ids over time**, or called per launch with a changing value.
- **`viewDidAppear` / `viewDidDisappear` overrides that don't call `super`** — the screen is never reported.
- **Wrapping reports in `DispatchQueue.main` / `@MainActor` hops** — unnecessary; they're thread-safe.
- **`KeewanoDisable*` flags** without a clear reason.
- **Manual reports of auto-captured events** (launch, foreground/background, connectivity, memory warning, uncaught exceptions).
- **`markAsTestUser` on builds already routed to the dev project.**
- **`KeewanoEndpoint` / `KeewanoProxyAuthBearer` in a release build**, or a non-HTTPS endpoint.
- **Hardcoded API key** in source, or prod key reachable from Debug builds.
- **Personal data inside labels or `logError` messages.**
- **Custom swizzling of `viewDidAppear` / `sendAction`** alongside the SDK.
- **Customer-side integration files named `Keewano*.swift`** (other than the generated file).

---

## Pointers

- Docs: <https://docs.keewano.com/sdks/ios-sdk>
- Sample app: `Sample/KeewanoSample.xcodeproj` in the SDK repo (deep-link forwarding, a button per event type)
- Codegen: <https://github.com/Keewano/keewano-codegen>
- Dashboard: <https://app.keewano.com>
