import Foundation

// Argument checks for the public report API. `internal` rather than `private` because the report
// methods that call them live in other files of this extension.
extension KeewanoSDK {

    // MARK: - Argument validation
    //
    // Checked once here, at the boundary — never in KBuffer. The primitives are on the hot path of
    // every event and run inside locks on the app's own threads, so a `precondition` down there would
    // surface as a crash thrown out of a public report* call. Here there is still a caller to blame
    // and a sane fallback: log which argument was wrong and drop the event.
    //
    // Two failure shapes: numbers (the API takes `Int64`, the wire carries `uint32`, and the gap used
    // to resolve as a silent mask — a refund modelled as -100 arrived as ~4.29e9), and strings (an
    // empty/whitespace value is structurally valid, so it uploaded cleanly and became an
    // unattributable bucket in the exact dimension the event exists to segment by).

    /// Longest dimension value we put on the wire; longer values are truncated, not dropped, so a
    /// chatty caller loses precision instead of the whole event.
    static let MAX_STRING_LENGTH = 256

    /// Error messages carry stack traces, so they get a far larger budget — and are truncated, never
    /// dropped for length: a clipped trace is worth far more than no error at all.
    static let MAX_ERROR_LENGTH = 8 * 1024

    /// Validates a dimension value: blank is rejected (nothing useful to record → drop the event),
    /// over-long is truncated to `maxLength`. Returns nil if the event should be dropped.
    static func nonBlank(_ value: String, _ param: String, maxLength: Int = MAX_STRING_LENGTH) -> String? {
        if value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            KLog.error_private("\(param) must not be empty; event dropped.")
            KLog.error("Parameter must not be empty; event dropped.")
            return nil
        }
        if value.count > maxLength {
            KLog.warn_private("\(param) is \(value.count) chars; truncated to \(maxLength).")
            KLog.warn("Parameter value length \(value.count) chars; truncated to \(maxLength).")
            return String(value.prefix(maxLength))
        }
        return value
    }

    static func validUInt32(_ value: Int64, _ param: String) -> Bool {
        if value < 0 || value > Int64(UInt32.max) {
            KLog.error_private("\(param) (\(value)) is out of range 0...\(UInt32.max); event dropped.")
            KLog.error("Parameter value (\(value)) is out of range 0...\(UInt32.max); event dropped.")
            return false
        }
        return true
    }

    static func validUInt16(_ value: Int, _ param: String) -> Bool {
        if value < 0 || value > Int(UInt16.max) {
            KLog.error_private("\(param) (\(value)) is out of range 0...\(UInt16.max); event dropped.")
            KLog.error("Parameter value (\(value)) is out of range 0...\(UInt16.max); event dropped.")
            return false
        }
        return true
    }

    static func validInt32(_ value: Int, _ param: String) -> Bool {
        if value < Int(Int32.min) || value > Int(Int32.max) {
            KLog.error_private("\(param) (\(value)) is out of range \(Int32.min)...\(Int32.max); event dropped.")
            KLog.error("Parameter value (\(value)) is out of range \(Int32.min)...\(Int32.max); event dropped.")
            return false
        }
        return true
    }

    /// Finiteness only — no sign check. A revenue amount must be non-negative (`validAmount`), but a
    /// custom-event float is an arbitrary measurement and may legitimately be negative. NaN/Infinity
    /// serialize to garbage either way.
    static func validFinite(_ value: Float, _ param: String) -> Bool {
        if !value.isFinite {
            KLog.error_private("\(param) (\(value)) must be a finite number; event dropped.")
            KLog.error("Parameter value (\(value)) must be a finite number; event dropped.")
            return false
        }
        return true
    }

    static func validAmount(_ value: Float, _ param: String) -> Bool {
        if !value.isFinite || value < 0 {
            KLog.error_private("\(param) (\(value)) must be a finite, non-negative number; event dropped.")
            KLog.error("Parameter value (\(value)) must be a finite, non-negative number; event dropped.")
            return false
        }
        return true
    }

    /// Validates an item list against the wire limits. Returns false — meaning drop the whole event —
    /// on the first bad entry, so a malformed economy event never lands half-written.
    ///
    /// Three ways a list is rejected, and each is a deliberate choice of *drop* over *repair*:
    ///
    ///  - **Too many entries.** The dispatcher can only write `MAX_ITEMS_PER_EVENT` of them, so a
    ///    longer list would arrive silently shortened. A partial economy event is not a smaller
    ///    event, it is a wrong one — balances that don't add up are worse than a gap.
    ///  - **A blank or over-long name.** Unlike a plain dimension value, which `nonBlank` truncates,
    ///    an item name is an *identifier* — it keys the item in the economy — so a clipped one is a
    ///    corrupted key. This also stops one giant name from pushing a single event past the batch
    ///    slicing threshold, which cannot split an event.
    ///  - **A count outside `uint32`**, which is what the wire format carries.
    ///
    /// `caller` names the reporting method in the log, because `param` alone ("items") does not say
    /// which of the six item-reporting entry points rejected the call.
    static func validItems(_ items: [Item], _ param: String, _ caller: String) -> Bool {
        if items.count > KEventDispatcher.MAX_ITEMS_PER_EVENT {
            KLog.error(
                "\(caller): '\(param)' has \(items.count) entries, over the "
                    + "\(KEventDispatcher.MAX_ITEMS_PER_EVENT) limit; event dropped.")
            return false
        }
        for item in items {
            let name = item.uniqItemName
            if name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || name.count > MAX_STRING_LENGTH {
                // Split as everywhere else in this file: the app's own strings go to the private log,
                // and the public one says what happened without quoting them.
                KLog.error_private(
                    "\(caller): '\(param)[\(name)]' is blank or over \(MAX_STRING_LENGTH) chars; event dropped.")
                KLog.error(
                    "\(caller): '\(param)' contains an item with a blank or over-\(MAX_STRING_LENGTH)-char "
                        + "name; event dropped.")
                return false
            }
            // Reuses the shared uint32 rule, which already logs with the same public/private split.
            guard validUInt32(item.count, "\(caller): '\(param)[\(name)].count'") else { return false }
        }
        return true
    }

    /// Whole seconds since 1970 for a registration date, or nil (logged) when the date is not in the
    /// past or does not fit an `Int64`. A `Date` can hold NaN, an infinity or an interval far past
    /// `Int64`, and `Int64(_:)` traps on those, which from a public report call would crash the app.
    static func pastEpochSeconds(_ date: Date, now: Date = Date()) -> Int64? {
        guard let seconds = Int64(exactly: date.timeIntervalSince1970.rounded(.towardZero)) else {
            KLog.warn("reportUserRegisteredBeforeSDKIntegration: date is out of range. Call ignored.")
            return nil
        }
        guard seconds < Int64(now.timeIntervalSince1970) else {
            KLog.warn("reportUserRegisteredBeforeSDKIntegration: date must be in the past. Call ignored.")
            return nil
        }
        return seconds
    }

    // Testing hooks for the boundary string limits (dimension vs error budgets). Not public API.
    /// Testing hook: the live dispatcher, so a test can assert on what the SDK actually buffered
    /// after driving the real `initialize` → auto-tracker → facade path.
    static func _testDispatcher() -> KEventDispatcher? { currentDispatcher() }

    static var _testMaxStringLength: Int { MAX_STRING_LENGTH }
    static var _testMaxErrorLength: Int { MAX_ERROR_LENGTH }
    static func _testCapDimension(_ value: String) -> String? { nonBlank(value, "test") }
    static func _testCapError(_ value: String) -> String? { nonBlank(value, "test", maxLength: MAX_ERROR_LENGTH) }
    static func _testValidUInt16(_ value: Int) -> Bool { validUInt16(value, "test") }
    static func _testValidUInt32(_ value: Int64) -> Bool { validUInt32(value, "test") }
    static func _testValidInt32(_ value: Int) -> Bool { validInt32(value, "test") }
    static func _testValidFinite(_ value: Float) -> Bool { validFinite(value, "test") }
    static func _testAcceptsItems(_ items: [Item]) -> Bool { validItems(items, "test", "test") }
    static func _testValidSingleByteGroup(_ group: Character) -> Bool { validSingleByteGroup(group, "test") }
    static var _testMaxItemsPerEvent: Int { KEventDispatcher.MAX_ITEMS_PER_EVENT }

    /// True if `group` can be written as the single byte the wire carries.
    ///
    /// Two ways to fail, both dropping the event. A grapheme cluster built from several scalars —
    /// `"e"` plus a combining accent, a flag, an emoji with a skin-tone modifier — is more than one
    /// character's worth of data however it is encoded. And a single scalar above 255 has no
    /// one-byte representation.
    ///
    /// Swift's `Character` already rules out the empty and multi-character cases that the other SDKs
    /// have to check for at runtime, so only the width is left to verify.
    static func validSingleByteGroup(_ group: Character, _ caller: String) -> Bool {
        if group.unicodeScalars.count == 1, let scalar = group.unicodeScalars.first,
            scalar.value <= UInt32(UInt8.max)
        {
            return true
        }
        KLog.error_private("\(caller): group '\(group)' does not fit in a single byte; event dropped.")
        KLog.error(
            "\(caller): 'group' must be a character that fits in one byte (code point 0...255); "
                + "event dropped.")
        return false
    }
}
