# Changelog

All notable changes to the Keewano iOS SDK. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and the project uses
[Semantic Versioning](https://semver.org/).

## [1.1.0] - 2026-12-13

### Added

- **`KeewanoSDK.resetState()`** anonymizes the user, for example on sign-out: it clears the user id and
  starts a new install id and data session. Consent, the test-user marker and custom-event definitions
  are kept, and the launch metadata is reported again under the new identity. Events collected before
  the reset still upload under the old identity. `installId()` returns the new id afterwards.
- **Signed-integer and float custom events.** `KeewanoCodegen.reportCustomEventInt(_:_:)` backs the
  generated wrappers for signed-integer events. It takes the value as `Int` and drops a value outside
  the `Int32` range with a logged warning instead of crashing.
- **An optional Claude Code skill** (`skill/keewano-ios-sdk/`) that helps you instrument an app: it
  surveys the project for gaps, proposes small events at specific places and flags iOS-specific traps.
  See the README for how to install it.

### Changed

- **The minimum supported version is now iOS 15** (was iOS 18), so apps that still support iOS 15–17
  can add the SDK. Nothing changes in the events the SDK sends.
- **A `429` or `503` from the ingress is throttling, never data loss.** Such a batch does not count
  toward the 10 refusals after which a batch is dropped; the SDK keeps it and sends nothing until the
  server's `Retry-After` has passed (1–300 s, plus up to 20 % random jitter so clients don't retry in
  lockstep), or 30 s when the header is missing or is an HTTP date. New events are still saved to disk
  meanwhile, but don't start an upload early. A throttled custom-event lookup or registration holds
  uploads the same way.
- **No more 5-second flush timer.** Events are written to disk when a batch fills up, when the app
  goes to the background, on a crash, or on a consent change, instead of every 5 s while the app is
  open. This avoids a stream of tiny batch files. A session killed in the foreground without a crash
  report (a Swift trap, a fatal signal, an out-of-memory or watchdog kill) can lose the events it had
  not yet written.
- **Onboarding milestones are sent with the name you give them**, no longer numbered on the device.
- **`KeewanoCustomEventSet` is `Sendable`**, so the generated `KeewanoCustomEvents.set` compiles in
  Swift 6 language mode.
- **CocoaPods installs from the GitHub repository and a release tag**:
  `pod 'KeewanoSDK', :git => 'https://github.com/keewano/keewano-ios-sdk.git', :tag => '1.1.0'`.
  The SDK is not on the CocoaPods registry.
- **The documentation moved to [docs.keewano.com](https://docs.keewano.com/sdks/ios-sdk)**; the README
  is now a short quick start that links to it.

### Fixed

- `reportUserRegisteredBeforeSDKIntegration` no longer crashes the app on a `Date` whose interval is
  `NaN`, infinite or beyond `Int64`; such a date is dropped with a logged warning.
- Rapidly moving the app between background and foreground could leave two upload loops running at
  once, uploading concurrently and never stopping. Only one loop now runs at a time.

## [1.0.0] - 2026-09-15

First public release.

[1.1.0]: https://github.com/Keewano/keewano-ios-sdk/releases/tag/1.1.0
[1.0.0]: https://github.com/Keewano/keewano-ios-sdk/releases/tag/1.0.0
