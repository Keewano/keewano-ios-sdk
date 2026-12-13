# Contributing to the Keewano iOS SDK

How to build and test the SDK itself. None of this is needed to use it.

## Prerequisites

- **Full Xcode**, not just the Command Line Tools. XCTest, the iOS SDK and the simulator all ship
  with Xcode; with only the Command Line Tools, `swift build` succeeds but `swift test` fails with
  `no such module 'XCTest'`. Check with `xcodebuild -version`.
- The SDK targets **iOS 15+** and builds in **Swift 6** language mode (swift-tools-version 6.0), so
  strict concurrency is enforced.
- Without a Mac: **Docker**, to run the off-device test suite (see below).

## Project layout

```
<repo directory>/
├── Package.swift                        # Swift Package Manager manifest
├── KeewanoSDK.podspec                   # CocoaPods spec
├── Sources/KeewanoSDK/
│   ├── KeewanoSDK.swift                 # public API + initialize
│   ├── KeewanoSDK+Reporting.swift       # the reportXxx API
│   ├── KeewanoConfig.swift              # configuration / Info.plist keys
│   ├── KeewanoCustomEvents.swift        # public seam the custom-events codegen targets
│   ├── PrivacyInfo.xcprivacy            # privacy manifest
│   ├── Platform/                        # UIKit / MetricKit layer: automatic event capture
│   └── Internal/                        # engine, no UIKit (not part of the public API)
│       ├── KEventDispatcher.swift       # double-buffered batching + send loop
│       ├── KBatch.swift / KSerializer.swift  # .kwub batch format
│       ├── KBuffer.swift / KGuid.swift  # byte-exact wire encoding
│       ├── KNetwork.swift               # HTTP transport (K-* headers)
│       ├── KStorage.swift               # durable identifiers / consent
│       └── KEvents.swift                # permanent event IDs
├── Tests/KeewanoSDKTests/               # unit tests
├── Sample/                              # runnable example app
├── ci/macos.yml                         # CI jobs that run on a Mac
├── skill/keewano-ios-sdk/               # optional Claude Code skill for integrators
├── docs/                                # user-facing guides (published to docs.keewano.com)
└── docs-internal/                       # wire format, codegen contract, internal settings
```

## Building & testing

```bash
swift build    # builds the module
swift test     # runs the regression suite on macOS
xcodebuild -scheme KeewanoSDK -destination 'platform=iOS Simulator,name=iPhone 17' test # runs tests on simulator
pod lib lint   # validates the CocoaPods spec
```

`swift test` on macOS does not compile `Platform/`; only the simulator run covers it.

Without a Mac, run the off-device suite (no `Platform/`, no iOS availability check) in Docker:

```bash
docker run --rm -v "$PWD:/src" -w /src swift:6.0 swift test
```

CI runs that suite on every push, and `ci/macos.yml` runs `swift test` on macOS, the simulator suite
and `pod lib lint`.

## Using a local build in an app

Point the app at your checkout instead of the published package.

- **Xcode:** File > Add Package Dependencies… > Add Local…, and choose the repository folder.
- **Swift Package Manager:** depend on it by path:

  ```swift
  .package(path: "../ios-sdk")
  ```

- **CocoaPods:** in the `Podfile`:

  ```ruby
  pod 'KeewanoSDK', :path => '../ios-sdk'
  ```

The app then builds against the working copy, the way `Sample/` does.
