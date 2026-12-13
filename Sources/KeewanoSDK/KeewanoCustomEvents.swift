import Foundation

/// The application's custom-event definition set, produced by the Keewano custom-events codegen and
/// handed to ``KeewanoSDK/initialize(config:customEvents:)``.
///
/// The SDK persists this set locally and registers it with the backend before uploading any batch
/// that was built against it, so the backend can decode the app's custom event ids.
///
/// You do not write this by hand — codegen emits it into **your** repository. See
/// `docs-internal/custom-events.md` for the file it generates.
///
/// A `version` of 0 means "no custom events" and short-circuits all custom-event work, which is also
/// what you get by not passing a set at all.
public struct KeewanoCustomEventSet: Sendable {

    /// Backend-known version/hash of this mapping (sent as `K-CustomEventHash`).
    public let version: UInt32
    /// Number of custom events defined in the set (sent as `K-CustomEventCount`).
    public let eventCount: UInt16
    /// The gzipped binary definitions uploaded to the backend.
    public let gzipData: [UInt8]

    /// The initializer codegen emits, taking the gzipped definitions as base64.
    ///
    /// Base64 rather than a `[UInt8]` literal on purpose: a byte-array literal of any real size is
    /// slow for the Swift compiler to type-check, and it bloats the generated file.
    ///
    /// Malformed base64 is a codegen bug, not something an app can fix at runtime, so it is reported
    /// and degrades to "no custom events" rather than trapping the host app's process.
    public init(version: UInt32, eventCount: UInt16, gzipBase64: String) {
        guard let data = Data(base64Encoded: gzipBase64), !data.isEmpty else {
            KLog.error(
                "KeewanoCustomEventSet: gzipBase64 is not valid base64 — custom events disabled. "
                    + "Re-run the Keewano custom-events codegen."
            )
            self.version = 0
            self.eventCount = 0
            self.gzipData = []
            return
        }
        self.version = version
        self.eventCount = eventCount
        self.gzipData = [UInt8](data)
    }

    /// Escape hatch for callers that already hold the raw gzipped bytes.
    public init(version: UInt32, eventCount: UInt16, gzipData: [UInt8]) {
        self.version = version
        self.eventCount = eventCount
        self.gzipData = gzipData
    }

    /// Maps onto the internal wire type the dispatcher and `KSerializer` use.
    var wireSet: CustomEventSet {
        CustomEventSet(version: version, eventCount: eventCount, gzipData: gzipData)
    }
}

/// The seam the Keewano custom-events codegen writes against. **Not for direct use from app code.**
///
/// Codegen emits a file into your repository — outside the SDK — containing typed reporters that
/// forward to these functions, so your app calls `KeewanoSDK.reportEnemyKilled("orc")` and never
/// touches this type. See `docs-internal/custom-events.md`.
///
/// Why this exists: the generated file lives in the app's own module, and Swift has no `partial class`
/// and no way for an out-of-module extension to reach `internal` members. So the bridge has to be
/// `public`. It is parked on its own namespace rather than on ``KeewanoSDK`` to keep it out of the way
/// of app developers browsing the real API.
///
/// Ids must be in the custom-event range (`2500...65535`); anything else is a codegen bug and is
/// reported and dropped rather than corrupting the event stream.
public enum KeewanoCodegen {

    /// An event with no payload.
    public static func reportCustomEvent(_ eventId: Int) {
        KeewanoSDK.reportCustomEvent(eventId)
    }

    /// A signed 32-bit payload.
    public static func reportCustomEvent(_ eventId: Int, _ value: Int32) {
        KeewanoSDK.reportCustomEvent(eventId, value)
    }

    /// A signed 32-bit payload taken as `Int`, so an out-of-range value is dropped with a log, not trapped.
    public static func reportCustomEventInt(_ eventId: Int, _ value: Int) {
        KeewanoSDK.reportCustomEventInt(eventId, value)
    }

    /// An unsigned payload, written as `uint32` on the wire. Generated wrappers taking `UInt32` widen
    /// to this.
    public static func reportCustomEvent(_ eventId: Int, _ value: Int64) {
        KeewanoSDK.reportCustomEvent(eventId, value)
    }

    /// A boolean payload.
    public static func reportCustomEvent(_ eventId: Int, _ value: Bool) {
        KeewanoSDK.reportCustomEvent(eventId, value)
    }

    /// A float payload.
    public static func reportCustomEvent(_ eventId: Int, _ value: Float) {
        KeewanoSDK.reportCustomEvent(eventId, value)
    }

    /// A string payload.
    public static func reportCustomEvent(_ eventId: Int, _ value: String) {
        KeewanoSDK.reportCustomEvent(eventId, value)
    }

    /// An x,y point of two unsigned 16-bit values. Named rather than overloaded because two `Int`
    /// parameters would otherwise be ambiguous against the single-payload overloads.
    ///
    /// `Int` rather than `UInt16`: an out-of-range value drops the event with a log, instead of
    /// forcing the caller through a `UInt16(...)` conversion that traps.
    public static func reportCustomEventUShortPair(_ eventId: Int, _ x: Int, _ y: Int) {
        KeewanoSDK.reportCustomEventUShortPair(eventId, x, y)
    }
}
