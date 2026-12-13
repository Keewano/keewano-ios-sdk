import Foundation

extension KeewanoSDK {

    // MARK: - Custom events (bridge for codegen-generated reporters)
    //
    // Codegen emits its file into the **app's** repository, not into the SDK, so the SDK can ship
    // through SPM/CocoaPods unmodified. That generated file cannot reach these `internal`
    // bridges across the module boundary, so it goes through the public ``KeewanoCodegen`` namespace,
    // which forwards here. The typed wrappers it emits are extensions on this class, so app code still
    // calls `KeewanoSDK.reportEnemyKilled("orc")`.
    //
    // See `docs-internal/custom-events.md` for the generated-file contract.
    //
    // Custom event ids are >= KEvents.CUSTOM_EVENT_ID_MIN; anything below is a codegen bug and is
    // dropped rather than corrupting the event stream.
    //
    // Payloads are validated to the same standard as the predefined API: a custom event should not be
    // able to put a negative "unsigned" value, a NaN, or a blank dimension on the wire when the same
    // value on a built-in event would be refused. These guards have to live in this hand-written
    // bridge rather than in the generated wrappers — the generated file is rewritten in full on every
    // regeneration, so anything added there is wiped, while every custom event passes through here.

    private static func isCustomId(_ eventId: Int) -> Bool {
        if eventId < Int(KEvents.CUSTOM_EVENT_ID_MIN) || eventId > Int(UInt16.max) {
            KLog.error(
                "reportCustomEvent: id \(eventId) is outside the custom-event range "
                    + "(\(KEvents.CUSTOM_EVENT_ID_MIN)...\(UInt16.max)); ignored."
            )
            return false
        }
        return true
    }

    static func reportCustomEvent(_ eventId: Int) {
        guard isCustomId(eventId) else { return }
        withDispatcher { $0.addEvent(UInt16(eventId)) }
    }

    /// No value check, and none is possible: an `Int32` maps one-to-one onto the `int32` the wire
    /// carries, so every value the parameter can hold is already exactly representable. The same goes
    /// for the `Bool` overload below. Contrast the ones that do validate — `Int64` is wider than its
    /// `uint32` field, `Float` admits NaN and infinities, `String` is unbounded and can be blank, and
    /// the pair is deliberately widened to `Int` to keep a trapping conversion out of the caller.
    static func reportCustomEvent(_ eventId: Int, _ value: Int32) {
        guard isCustomId(eventId) else { return }
        withDispatcher { $0.addEventInt(UInt16(eventId), value) }
    }

    static func reportCustomEventInt(_ eventId: Int, _ value: Int) {
        guard isCustomId(eventId) else { return }
        guard validInt32(value, "reportCustomEventInt(\(eventId)) value") else { return }
        withDispatcher { $0.addEventInt(UInt16(eventId), Int32(value)) }
    }

    static func reportCustomEvent(_ eventId: Int, _ value: Int64) {
        guard isCustomId(eventId) else { return }
        guard validUInt32(value, "reportCustomEvent(\(eventId)) value") else { return }
        withDispatcher { $0.addEventUInt(UInt16(eventId), value) }
    }

    static func reportCustomEvent(_ eventId: Int, _ value: Bool) {
        guard isCustomId(eventId) else { return }
        withDispatcher { $0.addEventBool(UInt16(eventId), value) }
    }

    static func reportCustomEvent(_ eventId: Int, _ value: Float) {
        guard isCustomId(eventId) else { return }
        guard validFinite(value, "reportCustomEvent(\(eventId)) value") else { return }
        withDispatcher { $0.addEventFloat(UInt16(eventId), value) }
    }

    static func reportCustomEvent(_ eventId: Int, _ value: String) {
        guard isCustomId(eventId) else { return }
        guard let value = nonBlank(value, "reportCustomEvent(\(eventId)) value") else { return }
        withDispatcher { $0.addEvent(UInt16(eventId), value) }
    }

    /// An x,y pair of unsigned 16-bit values — the shape `SCREEN_RESOLUTION` uses.
    ///
    /// Takes `Int` rather than `UInt16` on purpose. A generated wrapper handed an out-of-range value
    /// would otherwise have to convert with `UInt16(...)`, which **traps** — and an analytics SDK must
    /// never take its host down. Widening here and validating means a bad coordinate drops the event
    /// with a log, matching the rest of the public API.
    static func reportCustomEventUShortPair(_ eventId: Int, _ x: Int, _ y: Int) {
        guard isCustomId(eventId) else { return }
        guard validUInt16(x, "reportCustomEventUShortPair(\(eventId)) x") else { return }
        guard validUInt16(y, "reportCustomEventUShortPair(\(eventId)) y") else { return }
        withDispatcher { $0.addEventUShortPair(UInt16(eventId), UInt16(x), UInt16(y)) }
    }
}
