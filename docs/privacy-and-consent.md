# Privacy & consent

The SDK is built to make GDPR/CCPA compliance straightforward: it can buffer everything locally and
send nothing until the user agrees, and it honors withdrawal by deleting what it holds.

- [The consent model](#the-consent-model)
- [Enabling consent gating](#enabling-consent-gating)
- [Recording the user's choice](#recording-the-users-choice)
- [Withdrawal](#withdrawal)
- [Changing the requirement across app versions](#changing-the-requirement-across-app-versions)
- [What the SDK collects](#what-the-sdk-collects)
- [Privacy manifest](#privacy-manifest)

---

## The consent model

Consent gating is **off by default** — the SDK collects and uploads immediately, which is the right
choice for apps that don't operate under an opt-in regime. Turn it on and the SDK will *collect and
buffer to disk* but *upload nothing* until you record a decision.

Internally each install is always in one of four states, persisted across launches:

| State | Meaning | Uploading? |
|---|---|---|
| **notRequired** | Consent gating is off. | Yes |
| **pending** | Gating is on; the user has not decided yet. | No — buffered locally |
| **granted** | The user agreed. | Yes |
| **denied** | The user declined (or withdrew). | No — and buffered data is discarded |

You never set these directly; you enable the requirement (config) and record the user's yes/no
([`setUserConsent`](api-reference.md#setuserconsent)).

## Enabling consent gating

Set `requireUserConsent`, via `Info.plist`:

```xml
<key>KeewanoRequireUserConsent</key>
<true/>
```

or in code:

```swift
KeewanoSDK.initialize(config: KeewanoConfig(apiKey: "…", requireUserConsent: true))
```

New installs then start in **pending**: data accumulates on disk (subject to the 50 MB cap) but
nothing leaves the device.

## Recording the user's choice

Wire your consent dialog's result straight to:

```swift
KeewanoSDK.setUserConsent(true)   // granted — flush the buffer and keep collecting
KeewanoSDK.setUserConsent(false)  // denied  — discard the buffer and stop
```

The decision is persisted, so you only need to ask once; on later launches the SDK resumes in the
recorded state.

## Withdrawal

**Withdrawal is honored from any state, including after a prior `true`.** Calling
`setUserConsent(false)`:

- deletes the event batches still on disk,
- discards what is buffered in memory, and
- stops uploading.

This is the mechanism behind GDPR Art. 7(3) ("it shall be as easy to withdraw as to give consent").
Wire it directly to your opt-out toggle — it is not a no-op for users who previously agreed.

## Changing the requirement across app versions

If you ship with `requireUserConsent = false` and later flip it to `true`, installs that were **never
asked** move from *notRequired* to *pending* on their next launch, rather than keeping the permissive
setting they were created under. A decision the user **actually made** (granted or denied) always
outranks a config change and is preserved in both directions.

## What the SDK collects

The SDK collects behavioral and technical analytics — see [Automatic tracking](automatic-tracking.md)
for the automatic events and the [API reference](api-reference.md) for what you report explicitly.

Identity is **anonymous by default**: a random per-install ID
([`installId`](api-reference.md#installid)) minted on first launch. The SDK reads **no advertising
identifier** — it references neither `ASIdentifierManager` nor `identifierForVendor` — collects no
location, and shows no `AppTrackingTransparency` prompt. The install ID does not survive a reinstall
and is not shared with other apps.

You may associate your own user id with an install via [`setUserId`](api-reference.md#setuserid);
what that id means, and its lawful basis, is yours to define.

## Privacy manifest

The SDK ships `PrivacyInfo.xcprivacy`, so App Store Connect can account for it without anything on
your side. It declares:

| Collected data type | Linked to user | Used for tracking | Purpose |
|---|---|---|---|
| Product interaction | Yes | No | Analytics |
| Purchase history | Yes | No | Analytics |
| Crash data | Yes | No | Analytics |
| Performance data | Yes | No | Analytics |
| Other diagnostic data | Yes | No | Analytics |
| User ID | Yes | No | Analytics |

Everything is declared as *linked to the user*, because every event carries the install ID in the
`K-InstallId` header. `NSPrivacyTracking` is **false** and `NSPrivacyTrackingDomains` is empty: the
SDK sends only to the ingress you configure, uses no advertising identifier, and joins nothing with
third-party sources.

It also declares two required-reason API uses, both incidental to a feature rather than the point of
one:

| Category | Reason | Why |
|---|---|---|
| `SystemBootTime` | `35F9.1` | A monotonic clock times the flush interval on the upload thread. |
| `FileTimestamp` | `C617.1` | File sizes are totalled to enforce the 50 MB disk cap on pending batches. |

**Your app's own manifest still needs to cover what your code collects** — the SDK's manifest speaks
only for the SDK.
