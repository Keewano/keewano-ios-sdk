# Automatic tracking

A large part of the SDK's value is that it captures behavioral and technical context **with no code
on your side**. Once initialized, it hooks into UIKit and reports the events below automatically.
This is why the manual [UI event](api-reference.md#ui-events) calls are only needed for custom UI
systems the platform hooks can't observe.

- [Launch events](#launch-events)
- [Runtime events](#runtime-events)
- [Screen tracking, UIKit and SwiftUI](#screen-tracking-uikit-and-swiftui)
- [The one thing you must forward](#the-one-thing-you-must-forward)
- [What you can turn off](#what-you-can-turn-off)

---

## Launch events

Once per session, at initialization, the SDK reports a device/app context preamble:

| Event | Contents |
|---|---|
| `APP_LAUNCH` | The host app's `CFBundleShortVersionString` (reports "undefined" if it genuinely cannot be read). |
| `PLATFORM` | `"iOS"`. |
| `DEVICE_TYPE` | Vendor and hardware identifier, e.g. `"Apple iPhone15,3"`. |
| `OS` | System name and version, e.g. `"iOS 18.4"`. |
| `RAM_SIZE` | Physical RAM in MB. |
| `SCREEN_RESOLUTION` | Native screen width × height in pixels, in portrait orientation. |
| `SYSTEM_LANG` | The device's language as an English display name, e.g. `"English"`, `"German"`. |

> Values that cannot be genuinely determined are **omitted rather than sent as empty/zero** — an
> empty value would otherwise read downstream as a real "unknown" cohort and absorb every affected
> session in a primary segmentation dimension.

`COUNTRY` is deliberately **not** reported. The only value iOS could supply is the device's region
*setting*, which is not the user's location, and the payload format has never been agreed with the
backend. If your app knows the country independently, there is currently no public method for it —
raise it with us rather than encoding it into another dimension.

## Runtime events

Throughout the session, the SDK observes the platform and reports:

| Source | Event(s) | Notes |
|---|---|---|
| App foreground / background | `APP_RESUME` / `APP_PAUSE` | These define session boundaries. Backgrounding also flushes buffered events to disk, under a background assertion so the write completes. |
| View-controller transitions | `WINDOW_OPEN` / `WINDOW_CLOSE` | One per screen shown/hidden — see [below](#screen-tracking-uikit-and-swiftui). |
| Control taps | `BUTTON_CLICK` | Every `UIControl` action, captured by swizzling `UIApplication.sendAction`, so it needs no view-tree hit-testing. |
| Connectivity changes | `INTERNET_CONNECTED` / `INTERNET_DISCONNECTED` | From `NWPathMonitor`; no permission needed. |
| Memory pressure | `LOW_MEM_WARNING` | From `UIApplication.didReceiveMemoryWarningNotification`. |
| Uncaught Objective-C exceptions | `ERROR_MSG` | The exception, its reason and its stack. The SDK chains to any previously-installed handler, so it never swallows a crash, and persists the report synchronously so it survives the process dying. |

**Control taps are named** by `accessibilityIdentifier`, then `accessibilityLabel`, then a button's
title, falling back to the class name. **Set `accessibilityIdentifier` on your controls** — otherwise
these arrive as `UIButton` and tell you nothing.

### Prior-session abnormal exits

Most crashes never reach an in-process handler: a Swift runtime trap, a fatal signal, a watchdog
hang, or an OOM kill leaves no opportunity to run code. The SDK picks these up from **MetricKit** on
a later launch and reports them as `ERROR_MSG` — crashes, hangs, and CPU/disk resource exceptions —
each reported exactly once thanks to a persisted watermark.

> **The simulator never generates MetricKit payloads.** This path is only observable on a real
> device, and the OS delivers on its own schedule (typically the next launch, at most once a day).
> Seeing nothing here in the simulator is expected, not a failure.

## Screen tracking, UIKit and SwiftUI

Screen transitions come from swizzling `UIViewController.viewDidAppear` / `viewDidDisappear` — a view
controller being the unit of screen on iOS. How a screen gets its name depends on where it comes
from:

| Screen | Reported as |
|---|---|
| Your `UIViewController` subclass | Its class name, e.g. `ShopViewController`. |
| A SwiftUI screen in a hosting controller | The root view's type, e.g. `ProfileView`. Modifiers like `.padding()` don't change it. |
| A pure-SwiftUI `NavigationStack` destination | Its `navigationTitle`, because the view type is erased before the controller sees it. |

UIKit's own containers (`UINavigationController`, `UITabBarController`) and private classes are
skipped, so they don't bury your real screens in noise. Classification is by where the class was
**compiled**, not by how it is named — so an app screen called `UIProfileViewController` is still
reported.

Two limits worth knowing:

- A **pure-SwiftUI root** reports twice: once as the outer hosting controller (by root view type) and
  once as the stack's first entry (by title). Both names are truthful.
- A view controller that **overrides `viewDidAppear` without calling `super`** is never reported. The
  swizzle replaces `UIViewController`'s implementation, so it is only reached through a `super` call.

Localized `navigationTitle`s are why SwiftUI navigation has
[its own off switch](configuration.md#why-swiftui-has-its-own-switch).

## The one thing you must forward

**Deep links.** They arrive in your app or scene delegate callbacks, which the SDK cannot observe
without swizzling *your* delegate. If you don't forward them, no `DEEP_LINK_ACTIVATED` event is ever
reported — see [Getting started, step 4](getting-started.md#4-forward-deep-links). This is the only
automatic event an integrator can silently lose.

## What you can turn off

Each automatic feature has an off switch, as an `Info.plist` key or a `KeewanoConfig` property. See
the [Configuration reference](configuration.md#infoplist-keys) for the full table.

| Feature | Info.plist key | Config property |
|---|---|---|
| Control taps | `KeewanoDisableButtonTracking` | `disableButtonTracking` |
| Screen transitions (all) | `KeewanoDisableViewControllerTracking` | `disableViewControllerTracking` |
| SwiftUI navigation only | `KeewanoDisableSwiftUINavigationTracking` | `disableSwiftUINavigationTracking` |
| Connectivity changes | `KeewanoDisableConnectivityTracking` | `disableConnectivityTracking` |

Uncaught-exception reporting and the MetricKit path have no off switch; the handler chains to
whatever was installed before it, so it coexists with other crash reporters.

> Automatic click tracking is **recommended on**: those interactions give the Keewano AI analyst the
> behavioral context that makes the rest of your data far more useful. Disable it only if you have a
> specific reason.
