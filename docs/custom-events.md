# Custom events

The SDK's [built-in events](api-reference.md) cover common monetization, economy, and progression
cases. **Custom events** let you record anything specific to your app — `enemy_killed`,
`level_started`, `chest_opened` — and have them read like first-class SDK calls:

```swift
KeewanoSDK.reportEnemyKilled("orc")
```

You don't write these methods by hand and you don't edit the SDK. You declare your events once, run
the **Keewano custom-events codegen**, and it generates typed reporter methods into your project.

- [When to use a custom event](#when-to-use-a-custom-event)
- [The workflow](#the-workflow)
- [Payload types](#payload-types)
- [Calling generated reporters](#calling-generated-reporters)
- [What gets added to your project](#what-gets-added-to-your-project)
- [Rules & gotchas](#rules--gotchas)

---

## When to use a custom event

Reach for a custom event when you want to track something the built-in API doesn't model. Prefer a
built-in method when one fits — `reportInAppPurchase`, `reportItemsExchange`,
`reportOnboardingMilestone` and friends carry structured meaning the Keewano analyst understands out
of the box. Use custom events for the gameplay- or product-specific signals unique to you.

## The workflow

Adding a custom event is three steps:

1. **Declare the event** — its name and the type of payload it carries, if any — in your Keewano
   custom-events definitions. The codegen maintains that file for you:

   ```bash
   keewano-codegen add EnemyKilled --type string
   ```

2. **Run the codegen.** The
   [Keewano custom-events codegen](https://github.com/Keewano/keewano-codegen) reads your
   definitions and writes one Swift file into your app target:

   ```bash
   keewano-codegen --target swift --code Sources/App
   ```

3. **Pass the set at startup** and call the generated method (see below).

### Getting the codegen

It is a build-time tool and never ships inside your app:

```bash
pip install keewano-codegen               # a standalone executable, no Node
npm install --save-dev @keewano/codegen   # Node 20+
```

Both are the same generator. Its [README](https://github.com/Keewano/keewano-codegen#readme) is the
reference for the definitions file format, every flag and command, and the
[`--target swift` walkthrough](https://github.com/Keewano/keewano-codegen#targets) the command above
comes from. An Xcode build phase or an SPM build-tool plugin can run it during the build instead, so
the generated file need not be committed.

> **Shipping on more than one platform?** If the same events are reported from an Android app or a
> backend, keep **one** definitions file — in its own repository or one shared directory — and
> generate from it in every project rather than copying it. The event set's identity is a hash over
> the file, so two copies that drift report as two different schemas. See
> [Sharing one definitions file across SDKs](https://github.com/Keewano/keewano-codegen#sharing-one-definitions-file-across-sdks).

Unlike the Android SDK, the generated file must be handed to the SDK explicitly, because a Swift
package cannot read an asset from your app bundle the way an Android library reads from `assets/`:

```swift
KeewanoSDK.initialize(customEvents: KeewanoCustomEvents.set)
```

Omit that argument and custom events are simply inert — the built-in API keeps working.

## Payload types

A custom event carries at most one payload value. The supported types:

| Payload | Generated method parameter | Example |
|---|---|---|
| *(none)* | — | `KeewanoSDK.reportDailyBonusClaimed()` |
| Integer (signed) | `Int32` | `KeewanoSDK.reportScoreDelta(-25)` |
| Integer (unsigned) | `Int64` | `KeewanoSDK.reportEnterMainLevel(12)` |
| Boolean | `Bool` | `KeewanoSDK.reportTutorialSkipped(true)` |
| Float | `Float` | `KeewanoSDK.reportDifficultyMultiplier(1.5)` |
| String | `String` | `KeewanoSDK.reportEnemyKilled("orc")` |
| Point (x, y) | `Int, Int` | `KeewanoSDK.reportTapPosition(240, 880)` |

The exact parameter type is chosen by the codegen from how you declared the event. Payloads are
validated the same way as [built-in events](api-reference.md#validation--drop-rules): a blank string,
an out-of-range unsigned value, or a `NaN`/infinite float drops the event with a logged warning.

> The unsigned and point types are **wider in the wrapper than on the wire** on purpose. A narrow
> parameter would force you to write `UInt32(value)` or `UInt16(x)` at the call site, and those
> **trap** when the value doesn't fit — negative being the easy case, reachable from any quantity
> computed by subtraction. Passed wide, an out-of-range value is dropped with a log instead of taking
> your app down.

## Calling generated reporters

The generated methods are `public static` members in an `extension KeewanoSDK`, so at the call site
they look exactly like built-in methods, with no extra import beyond `KeewanoSDK` itself:

```swift
import KeewanoSDK

KeewanoSDK.reportEnemyKilled("orc")
KeewanoSDK.reportEnterMainLevel(7)
```

Like every SDK call, they are safe from any thread, never throw, and are dropped with a warning if
the SDK isn't initialized.

## What gets added to your project

The codegen writes (**and overwrites**) one file inside your **app** target:

| File | What it is |
|---|---|
| `KeewanoCustomEvents.Generated.swift` | The `KeewanoSDK.reportXxx(...)` reporters, plus the event-set definition the SDK loads. |

Commit it with your source. You never edit it by hand — see the rules below.

It lives in **your** repository rather than inside the SDK. Swift has neither `partial class` nor
cross-module `internal`, so a generated file inside a packaged SDK could not be replaced by you and
would be wiped by every SDK upgrade. Keeping it in your app means SDK updates never touch it.

## Rules & gotchas

- **Don't hand-edit the generated file.** It is overwritten in full on every codegen run; changes are
  lost. To add an event, change your definitions and re-run.
- **Event ids are permanent.** Once an event has an id, that id must never change or be reused for a
  different event — the backend keys analytics off it. Adding new events is always safe; renumbering
  or repurposing an old id corrupts historical data.
- **Pass the set at startup.** Without `initialize(customEvents:)` the SDK has no definitions to
  match, so custom events are dropped while everything else keeps working.
- **A missing or stale set is safe.** The SDK degrades to "no custom events" rather than failing, so
  a build that hasn't run the codegen yet still initializes normally.
- **`KeewanoCodegen` is not for you.** That public namespace exists only for generated wrappers to
  call. Use the generated `reportXxx` methods, never `KeewanoCodegen` directly.

Working on the generator itself rather than using it? The contract it implements — the encoding, the
id numbering and the hash that identifies an event set — is
[The frozen contract](https://github.com/Keewano/keewano-codegen#the-frozen-contract) in the codegen's own README.
