import XCTest
@testable import KeewanoSDK

/// Input-validation boundaries on the public API.
///
/// The two string budgets — dimension values (`MAX_STRING_LENGTH` = 256) and error messages
/// (`MAX_ERROR_LENGTH` = 8 KB) — both truncate rather than drop for length, and both drop a blank
/// value. The numeric budgets drop the event instead, since a clamped number is a wrong number.
final class KStringLimitsTest: XCTestCase {

    func testBudgetsAreTheExpectedSizes() {
        XCTAssertEqual(256, KeewanoSDK._testMaxStringLength)
        XCTAssertEqual(8 * 1024, KeewanoSDK._testMaxErrorLength)
    }

    func testDimensionValueTruncatedToMaxStringLength() {
        let long = String(repeating: "x", count: 300)
        XCTAssertEqual(256, KeewanoSDK._testCapDimension(long)?.count)
    }

    func testShortDimensionValueIsUntouched() {
        XCTAssertEqual("play", KeewanoSDK._testCapDimension("play"))
    }

    func testBlankDimensionValueIsDropped() {
        XCTAssertNil(KeewanoSDK._testCapDimension("   "))
        XCTAssertNil(KeewanoSDK._testCapDimension(""))
    }

    func testErrorTruncatedToMaxErrorLength() {
        let long = String(repeating: "e", count: 9_000)
        XCTAssertEqual(8 * 1024, KeewanoSDK._testCapError(long)?.count)
    }

    func testBlankErrorIsDropped() {
        XCTAssertNil(KeewanoSDK._testCapError("   "))
    }

    /// The two budgets are genuinely different: a 300-char value is truncated as a dimension but kept
    /// whole as an error.
    func testErrorBudgetIsLargerThanDimensionBudget() {
        let msg = String(repeating: "e", count: 300)
        XCTAssertEqual(256, KeewanoSDK._testCapDimension(msg)?.count)
        XCTAssertEqual(300, KeewanoSDK._testCapError(msg)?.count)
    }

    // MARK: - Item-name safeguard (dropped, not truncated — the name is an identifier)

    // MARK: - uint16 coordinates (reportCustomEventUShortPair)
    //
    // The bridge takes `Int` rather than `UInt16` so an out-of-range coordinate can be dropped with a
    // log. Were it `UInt16`, a caller holding an `Int` would have to write `UInt16(value)`, which
    // traps — an analytics SDK must not be able to take its host down over a bad coordinate.

    func testUInt16BoundsAcceptTheWholeRange() {
        XCTAssertTrue(KeewanoSDK._testValidUInt16(0))
        XCTAssertTrue(KeewanoSDK._testValidUInt16(1))
        XCTAssertTrue(KeewanoSDK._testValidUInt16(65_535))
    }

    func testUInt16BoundsRejectNegatives() {
        XCTAssertFalse(KeewanoSDK._testValidUInt16(-1))
        XCTAssertFalse(KeewanoSDK._testValidUInt16(Int.min))
    }

    func testUInt16BoundsRejectValuesPastTheWireLimit() {
        XCTAssertFalse(KeewanoSDK._testValidUInt16(65_536))
        XCTAssertFalse(KeewanoSDK._testValidUInt16(70_000))
        XCTAssertFalse(KeewanoSDK._testValidUInt16(Int.max))
    }

    // MARK: - Custom-event payload budgets
    //
    // A custom event must not be able to put a value on the wire that the same value on a predefined
    // event would be refused for. The guards live in the hand-written bridge, not the generated file,
    // because the generated file is rewritten in full on every regeneration.

    func testUInt32BoundsAcceptTheWholeRange() {
        XCTAssertTrue(KeewanoSDK._testValidUInt32(0))
        XCTAssertTrue(KeewanoSDK._testValidUInt32(Int64(UInt32.max)))
    }

    /// The API takes `Int64` while the wire carries `uint32`; the gap used to resolve as a silent
    /// mask, so anything outside the range drops the event instead.
    func testUInt32BoundsRejectNegativesAndOverflow() {
        XCTAssertFalse(KeewanoSDK._testValidUInt32(-1))
        XCTAssertFalse(KeewanoSDK._testValidUInt32(Int64(UInt32.max) + 1))
        XCTAssertFalse(KeewanoSDK._testValidUInt32(Int64.max))
    }

    func testFiniteAcceptsOrdinaryFloats() {
        XCTAssertTrue(KeewanoSDK._testValidFinite(0))
        XCTAssertTrue(KeewanoSDK._testValidFinite(1.5))
        XCTAssertTrue(KeewanoSDK._testValidFinite(Float.greatestFiniteMagnitude))
    }

    /// Deliberately *not* a sign check: a revenue amount must be non-negative, but a custom-event
    /// float is an arbitrary measurement — a temperature delta or a score swing may be negative.
    func testFiniteAcceptsNegativesUnlikeAnAmount() {
        XCTAssertTrue(KeewanoSDK._testValidFinite(-1))
        XCTAssertTrue(KeewanoSDK._testValidFinite(-Float.greatestFiniteMagnitude))
    }

    func testFiniteRejectsNaNAndInfinity() {
        XCTAssertFalse(KeewanoSDK._testValidFinite(.nan))
        XCTAssertFalse(KeewanoSDK._testValidFinite(.infinity))
        XCTAssertFalse(KeewanoSDK._testValidFinite(-.infinity))
    }

    // MARK: - A/B test group (one byte on the wire)

    /// ASCII letters and digits — what an A/B group realistically is.
    func testAsciiGroupsAreAccepted() {
        for group in "ABCXYZ0189" {
            XCTAssertTrue(KeewanoSDK._testValidSingleByteGroup(group), String(group))
        }
    }

    /// A scalar in 128...255 still fits in one byte, so it is accepted even though its UTF-8 encoding
    /// would take two.
    func testALatin1GroupIsAccepted() {
        XCTAssertTrue(KeewanoSDK._testValidSingleByteGroup("\u{00E9}"))  // é
        XCTAssertTrue(KeewanoSDK._testValidSingleByteGroup("\u{00FF}"))  // ÿ — the boundary
    }

    /// One past the boundary, and beyond: no single-byte representation exists.
    func testGroupsAboveTheByteRangeAreRejected() {
        XCTAssertFalse(KeewanoSDK._testValidSingleByteGroup("\u{0100}"))  // Ā, first scalar over 255
        XCTAssertFalse(KeewanoSDK._testValidSingleByteGroup("\u{2192}"))  // →
        XCTAssertFalse(KeewanoSDK._testValidSingleByteGroup("👍"))
    }

    /// A grapheme cluster can be several scalars even when it looks like one character — more than a
    /// byte's worth of data however it is encoded.
    func testMultiScalarGroupsAreRejected() {
        XCTAssertFalse(KeewanoSDK._testValidSingleByteGroup("e\u{0301}"))  // "e" + combining acute
        XCTAssertFalse(KeewanoSDK._testValidSingleByteGroup("🇮🇱"))  // regional-indicator pair
        XCTAssertFalse(KeewanoSDK._testValidSingleByteGroup("👍🏽"))  // emoji + skin-tone modifier
    }

    func testItemWithValidNameAndCountIsAccepted() {
        XCTAssertTrue(KeewanoSDK._testAcceptsItems([Item("gold", 5), Item("gem", 1)]))
    }

    func testItemWithOverLongNameDropsTheEvent() {
        let longName = String(repeating: "x", count: KeewanoSDK._testMaxStringLength + 1)
        XCTAssertFalse(KeewanoSDK._testAcceptsItems([Item(longName, 1)]))
    }

    func testItemWithBlankNameDropsTheEvent() {
        XCTAssertFalse(KeewanoSDK._testAcceptsItems([Item("   ", 1)]))
    }

    func testItemWithOutOfRangeCountDropsTheEvent() {
        XCTAssertFalse(KeewanoSDK._testAcceptsItems([Item("gold", -1)]))
        XCTAssertFalse(KeewanoSDK._testAcceptsItems([Item("gold", Int64(UInt32.max) + 1)]))
    }

    /// The count boundary itself must still be accepted — the wire carries a `uint32`.
    func testItemCountAtTheUInt32LimitIsAccepted() {
        XCTAssertTrue(KeewanoSDK._testAcceptsItems([Item("gold", Int64(UInt32.max))]))
    }

    func testAnItemListAtTheLimitIsAccepted() {
        let atLimit = (0..<KeewanoSDK._testMaxItemsPerEvent).map { Item("item\($0)", 1) }
        XCTAssertTrue(KeewanoSDK._testAcceptsItems(atLimit))
    }

    /// One past the limit drops the whole event rather than being quietly shortened to fit.
    ///
    /// The dispatcher's `writeItems` can only encode `MAX_ITEMS_PER_EVENT` entries, so without this
    /// the event would still be sent — carrying a truncated economy, which is wrong data rather than
    /// less data. Android's `items()` draws the same line.
    func testAnItemListOverTheLimitDropsTheEvent() {
        let overLimit = (0...KeewanoSDK._testMaxItemsPerEvent).map { Item("item\($0)", 1) }
        XCTAssertFalse(KeewanoSDK._testAcceptsItems(overLimit))
    }

    func testAnEmptyItemListIsAccepted() {
        XCTAssertTrue(KeewanoSDK._testAcceptsItems([]))
    }

    // MARK: - Pre-SDK registration date

    private let now = Date(timeIntervalSince1970: 1_700_000_000)

    func testAPastDateIsItsWholeSecondsSince1970() {
        let date = Date(timeIntervalSince1970: 1_600_000_000.9)
        XCTAssertEqual(1_600_000_000, KeewanoSDK.pastEpochSeconds(date, now: now))
        // Toward zero, not floor: half a second before 1970 is second 0, as `Int64(_:)` gave.
        XCTAssertEqual(0, KeewanoSDK.pastEpochSeconds(Date(timeIntervalSince1970: -0.5), now: now))
    }

    func testAFutureOrPresentDateIsRefused() {
        XCTAssertNil(KeewanoSDK.pastEpochSeconds(now, now: now))
        XCTAssertNil(KeewanoSDK.pastEpochSeconds(now.addingTimeInterval(60), now: now))
    }

    /// `Int64(_:)` traps on these, and a trap in a public report call takes the host app down.
    func testADateThatDoesNotFitInt64IsRefusedNotTrapped() {
        for interval in [Double.nan, .infinity, -.infinity, -1e30] {
            let date = Date(timeIntervalSince1970: interval)
            XCTAssertNil(KeewanoSDK.pastEpochSeconds(date, now: now), "\(interval)")
        }
    }
}
