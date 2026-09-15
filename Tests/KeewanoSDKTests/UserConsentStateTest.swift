import XCTest
@testable import KeewanoSDK

/// Ordinals are persisted to disk, so this test locks their order and the fromOrdinal mapping.
final class UserConsentStateTest: XCTestCase {

    func testOrdinalsAreStable() {
        XCTAssertEqual(0, UserConsentState.notRequired.ordinal)
        XCTAssertEqual(1, UserConsentState.pending.ordinal)
        XCTAssertEqual(2, UserConsentState.granted.ordinal)
        XCTAssertEqual(3, UserConsentState.denied.ordinal)
    }

    func testFromOrdinalMapsValidValues() {
        XCTAssertEqual(.notRequired, UserConsentState.fromOrdinal(0))
        XCTAssertEqual(.pending, UserConsentState.fromOrdinal(1))
        XCTAssertEqual(.granted, UserConsentState.fromOrdinal(2))
        XCTAssertEqual(.denied, UserConsentState.fromOrdinal(3))
    }

    func testFromOrdinalFallsBackToPendingForOutOfRangeValues() {
        // A corrupt/unknown ordinal must resolve to the closed state, never the permissive one.
        XCTAssertEqual(.pending, UserConsentState.fromOrdinal(-1))
        XCTAssertEqual(.pending, UserConsentState.fromOrdinal(99))
    }
}
