import Foundation
#if canImport(os)
import os
#endif

/// The SDK's diagnostic logging, kept to the few cases where an integrator has made a mistake we can
/// tell them about (no API key, an event before initialization, a malformed user id).
///
/// Uses the unified logging system, so messages carry the `com.keewano.sdk` subsystem and can be
/// filtered in Console.app.
///
/// The `_private` variants exist because some messages have to quote values the app supplied — an
/// item name, a milestone, a rejected parameter. Those go out as `%{private}@`, redacted in the logs
/// unless the device is configured to show private data, and the caller pairs them with a `%{public}@`
/// message describing what happened without the value. Keep that pairing: dropping the public half
/// leaves an integrator with `<private>` and nothing else, and putting an app-supplied string in the
/// public half leaks it into any log collector on the device.
enum KLog {

    #if canImport(os)

    private static let log = OSLog(subsystem: "com.keewano.sdk", category: "KeewanoSDK")

    // The format string is a literal and the message is built by the SDK itself, never by a remote
    // source, so `%{public}@` is safe and keeps the text readable instead of collapsing to <private>.
    static func debug(_ message: String) { os_log("%{public}@", log: log, type: .debug, message) }
    static func info(_ message: String) { os_log("%{public}@", log: log, type: .info, message) }
    static func warn(_ message: String) { os_log("%{public}@", log: log, type: .default, message) }
    static func error(_ message: String) { os_log("%{public}@", log: log, type: .error, message) }

    static func info_private(_ message: String) { os_log("%{private}@", log: log, type: .info, message) }
    static func warn_private(_ message: String) { os_log("%{private}@", log: log, type: .default, message) }
    static func error_private(_ message: String) { os_log("%{private}@", log: log, type: .error, message) }
    #else
    static func debug(_ message: String) { print("[KeewanoSDK] DEBUG: \(message)") }
    static func info(_ message: String) { print("[KeewanoSDK] INFO: \(message)") }
    static func warn(_ message: String) { print("[KeewanoSDK] WARN: \(message)") }
    static func error(_ message: String) { print("[KeewanoSDK] ERROR: \(message)") }

    static func info_private(_ message: String) { print("[KeewanoSDK] INFO: \(message)") }
    static func warn_private(_ message: String) { print("[KeewanoSDK] WARN: \(message)") }
    static func error_private(_ message: String) { print("[KeewanoSDK] ERROR: \(message)") }
    #endif
}
