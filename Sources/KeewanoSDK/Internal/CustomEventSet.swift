import Foundation

/// The gzipped custom-event definition set the SDK registers with the backend.
///
/// It is persisted locally by `KSerializer` (so the SDK need not rebuild it every launch and so
/// in case of version update prior to sending batches to the backend will have the events
/// definition to register with the back-end) and uploaded by `KNetwork.registerCustomEvents`. It
/// is **not** part of the `.kwub` wire format. A `version` of 0 means "no custom events"
/// and short-circuits all custom-event work.
final class CustomEventSet {
    /// Backend-known version/hash of this mapping (sent as `K-CustomEventHash`).
    let version: UInt32
    /// Number of custom events defined in the set (sent as `K-CustomEventCount`).
    let eventCount: UInt16
    /// The gzipped binary definitions uploaded to the backend.
    let gzipData: [UInt8]

    init(version: UInt32 = 0, eventCount: UInt16 = 0, gzipData: [UInt8] = []) {
        self.version = version
        self.eventCount = eventCount
        self.gzipData = gzipData
    }
}
