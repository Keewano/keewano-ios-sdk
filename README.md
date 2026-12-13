# Keewano iOS SDK

This is the official Keewano SDK for iOS. It enables seamless integration of KeewanoDB into your
iOS apps and games. You can use the SDK while storing data in KeewanoDB: its compact data format and
background processing let your application run smoothly under big data loads and with minimal
hardware requirements. KeewanoDB stores the data in an AI-native format and provides your
applications and agents with an agentic database, temporal memory and dynamic capabilities in one
place.

Learn more about querying data with [MCP](https://docs.keewano.com/analytics/mcp-for-agents),
[SQL](https://docs.keewano.com/sql-query-studio/guide) and
[LUA](https://docs.keewano.com/lua-scripting/guide).

## Getting started

Requires iOS 15+ and Swift 6.0.

**1. Add the package.** In Xcode: **File > Add Package Dependencies...**, enter
`https://github.com/keewano/keewano-ios-sdk.git` and add the `KeewanoSDK` library to your app
target. With CocoaPods, from the Git repository and a release tag (the SDK is not on the CocoaPods
registry, which is [becoming read-only](https://blog.cocoapods.org/CocoaPods-Specs-Repo/)):
`pod 'KeewanoSDK', :git => 'https://github.com/keewano/keewano-ios-sdk.git', :tag => '1.1.0'`.

**2. Add your API key** to the app's `Info.plist` under the `KeewanoAPIKey` key.

**3. Initialize once, as early as possible,** and forward deep links (the one event the SDK cannot
capture by itself):

```swift
import KeewanoSDK

func application(_ application: UIApplication,
                 didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?) -> Bool {
    KeewanoSDK.initialize()   // reads KeewanoAPIKey from Info.plist
    return true
}

func application(_ app: UIApplication, open url: URL,
                 options: [UIApplication.OpenURLOptionsKey: Any] = [:]) -> Bool {
    KeewanoSDK.reportDeepLink(url.absoluteString)
    return true
}
```

**4. Report events** from anywhere, on any thread:

```swift
KeewanoSDK.setUserId(UInt64(1_234_567_890))
KeewanoSDK.reportInAppPurchase("com.example.storage_100gb", priceUsdCents: 199)
KeewanoSDK.reportOnboardingMilestone("profile_completed")
```

## Install with AI

We also provide an optional [Claude Code skill](skill/keewano-ios-sdk/) to help you with the
integration:

```bash
mkdir -p ~/.claude/skills && cp -r skill/keewano-ios-sdk ~/.claude/skills/
```

## Documentation

For comprehensive guides, API references and further details on integrating the Keewano SDK into
your projects, visit our [Documentation Site](https://docs.keewano.com/sdks/ios-sdk).

## License

[Apache License 2.0](LICENSE.md).
