import Foundation

/// User consent state for GDPR/CCPA compliance. Raw values (ordinals) are persisted to disk, so
/// their order must not change.
enum UserConsentState: Int {
    case notRequired = 0
    case pending = 1
    case granted = 2
    case denied = 3

    /// The persisted ordinal.
    var ordinal: Int { rawValue }

    /// Maps a persisted ordinal back to a state. An unrecognized value means the consent file is
    /// corrupt, so this falls back to `.pending` — the *closed* state, which buffers locally and
    /// uploads nothing until the app makes an explicit decision. Falling back to `.notRequired` (the
    /// most permissive state) would resolve a damaged privacy gate into "permission granted", which is
    /// the one answer it must never give.
    static func fromOrdinal(_ ordinal: Int) -> UserConsentState {
        UserConsentState(rawValue: ordinal) ?? .pending
    }
}
