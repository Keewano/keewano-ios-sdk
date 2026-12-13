# Keewano iOS SDK — Claude Code Skill

A Claude Code skill that turns Claude into a proactive integration partner for the Keewano iOS SDK. Claude surveys your project for instrumentation gaps, proposes concrete event reports at specific file/line locations, flags anti-patterns, and helps you produce an event stream that tells the user's story.

Optional — install only if you use Claude Code. The Keewano iOS SDK itself does not require this.

## The SDK

Swift Package Manager: `https://github.com/keewano/keewano-ios-sdk.git` (add the `KeewanoSDK` library), or CocoaPods: `pod 'KeewanoSDK', :git => 'https://github.com/keewano/keewano-ios-sdk.git', :tag => '1.1.0'`. Requires iOS 15+ and Swift 6.

**Source & docs:** <https://github.com/Keewano/keewano-ios-sdk>

## Install

Copy the `keewano-ios-sdk/` folder into Claude Code's skills directory:

- Project-scoped: `<your-project>/.claude/skills/keewano-ios-sdk/SKILL.md`
- User-scoped: `~/.claude/skills/keewano-ios-sdk/SKILL.md`

Restart Claude Code. Verify by asking: "What skills do you have available?"

## Updating

When you upgrade the SDK, pull the latest version of this skill and re-copy the folder.
