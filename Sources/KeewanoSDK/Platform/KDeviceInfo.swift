import Foundation

/// The device/environment facts reported once per launch.
///
/// Gathered by the platform layer and handed to the facade, which writes them as the launch events
/// (`PLATFORM`, `DEVICE_TYPE`, `OS`, `RAM_SIZE`, `SCREEN_RESOLUTION`, `SYSTEM_LANG`).
/// Keeping it a plain value type means the facade's launch path is UIKit-free and builds off-device.
///
/// `APP_LAUNCH` is deliberately **not** here. Reading these facts needs the main thread (`UIScreen`
/// and `UIDevice` are `@MainActor`), so when `initialize` is called off it they are gathered a moment
/// later — and the backend depends on `APP_LAUNCH` arriving first. Its payload is only
/// `CFBundleShortVersionString`, which is thread-safe to read, so it is reported inline by the facade
/// via ``appVersion()`` and never waits for the hop.
///
/// Note there is no `country`: `COUNTRY` (event 26) is intentionally not part of the launch events —
/// see the comment in `KeewanoSDK.reportLaunchEvents`.
struct KDeviceInfo {
    /// Always `"iOS"` on device — the platform tag the backend expects.
    let platform: String
    /// Hardware identifier prefixed with the vendor, e.g. `"Apple iPhone15,3"` — a
    /// `"<manufacturer> <model>"` shape.
    let deviceType: String
    /// e.g. `"iOS 17.4"`.
    let os: String
    /// Physical RAM in whole megabytes.
    let ramMB: Int32
    /// Native screen width in pixels, clamped to `UInt16`.
    let screenWidth: UInt16
    /// Native screen height in pixels, clamped to `UInt16`.
    let screenHeight: UInt16
    /// The system language as an English display name, e.g. `"English"`, `"German"` — the payload
    /// format `SYSTEM_LANG` requires (a display name, not a locale code).
    let systemLanguage: String

    /// The app's `CFBundleShortVersionString`, or "" when it is missing.
    ///
    /// Outside the `#if` and separate from ``current()`` because it is the one launch fact that needs
    /// no UIKit and therefore no main thread: `Bundle` is safe to read from anywhere. That is what
    /// lets `APP_LAUNCH` be reported synchronously however `initialize` was called.
    static func appVersion() -> String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? ""
    }
}

#if canImport(UIKit)

import UIKit

extension KDeviceInfo {

    /// Reads the current device/environment facts. Every lookup is defensive: a missing or odd value
    /// degrades to an empty string / zero rather than failing initialization.
    @MainActor static func current() -> KDeviceInfo {
        let screen = nativeScreenSizeInPixels()
        return KDeviceInfo(
            platform: "iOS",
            deviceType: "Apple \(hardwareModel())",
            os: "\(UIDevice.current.systemName) \(UIDevice.current.systemVersion)",
            ramMB: Int32(clamping: ProcessInfo.processInfo.physicalMemory / (1024 * 1024)),
            screenWidth: screen.width,
            screenHeight: screen.height,
            systemLanguage: systemLanguageEnglishName()
        )
    }

    /// The hardware identifier (`"iPhone15,3"`). Under the simulator `hw.machine` reports the host
    /// Mac's architecture, so prefer the identifier the simulator advertises.
    private static func hardwareModel() -> String {
        if let simulated = ProcessInfo.processInfo.environment["SIMULATOR_MODEL_IDENTIFIER"], !simulated.isEmpty {
            return simulated
        }
        var size = 0
        guard sysctlbyname("hw.machine", nil, &size, nil, 0) == 0, size > 0 else { return "" }
        var buffer = [CChar](repeating: 0, count: size)
        guard sysctlbyname("hw.machine", &buffer, &size, nil, 0) == 0 else { return "" }
        // `sysctlbyname` reports a NUL-terminated C string; drop the terminator (and anything after
        // it) before decoding, since `String(decoding:)` would otherwise keep it as a real character.
        let bytes = buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }
        // `bytes` is [UInt8], not the Data this rule is about, and its failable suggestion would turn
        // this lossy-but-total decode into a nil the caller does not handle.
        // swiftlint:disable:next optional_data_string_conversion
        return String(decoding: bytes, as: UTF8.self)
    }

    /// `nativeBounds` is already in pixels and is reported in the device's portrait orientation, so
    /// the value is stable regardless of how the app is rotated when the SDK starts.
    @MainActor private static func nativeScreenSizeInPixels() -> (width: UInt16, height: UInt16) {
        let bounds = UIScreen.main.nativeBounds
        return (UInt16(clamping: Int(bounds.width)), UInt16(clamping: Int(bounds.height)))
    }

    private static func systemLanguageEnglishName() -> String {
        let english = Locale(identifier: "en")
        let preferred = Locale.preferredLanguages.first ?? Locale.current.identifier
        // `Locale.languageCode` was deprecated in iOS 16 in favour of the structured `language`
        // property, which does not exist on iOS 15. Both yield the bare code ("en" from "en-US"), so
        // the SYSTEM_LANG payload is the same on every version — which matters, since its format is
        // part of the backend contract.
        let locale = Locale(identifier: preferred)
        let code: String?
        if #available(iOS 16, *) {
            code = locale.language.languageCode?.identifier
        } else {
            code = locale.languageCode
        }
        guard let code else { return "" }
        return english.localizedString(forLanguageCode: code) ?? ""
    }
}

#else

extension KDeviceInfo {
    /// Off-Apple stub so the module still builds — and the facade's launch path still compiles — when
    /// UIKit is unavailable, which is how the engine is unit-tested on macOS. `@MainActor` to match the
    /// real implementation, so the facade needs no `#if` of its own.
    @MainActor static func current() -> KDeviceInfo {
        KDeviceInfo(
            platform: "iOS",
            deviceType: "",
            os: "",
            ramMB: 0,
            screenWidth: 0,
            screenHeight: 0,
            systemLanguage: ""
        )
    }
}

#endif
