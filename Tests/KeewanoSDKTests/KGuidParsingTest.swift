import XCTest
@testable import KeewanoSDK

/// Tests for `kguidFromString` (inverse of .NET Guid.ToString("D")).
///
/// The wrong-length / non-hex rejection cases are exercised through `kguidFromStringOrNil`, the
/// non-trapping variant the public `setUserId(_:)` uses. `kguidFromString` itself still fails a
/// `precondition` on bad input, and XCTest cannot catch that trap.
final class KGuidParsingTest: XCTestCase {

    func testAcceptsCanonicalDashedLowerCase() {
        let s = "12345678-9abc-def0-1122-334455667788"
        XCTAssertEqual(s, kguidFromString(s).description)
    }

    func testAcceptsUpperCaseAndNormalizesToLowerCase() {
        XCTAssertEqual(
            "12345678-9abc-def0-1122-334455667788",
            kguidFromString("12345678-9ABC-DEF0-1122-334455667788").description
        )
    }

    func testAccepts32HexCharsWithoutDashes() {
        XCTAssertEqual(
            "12345678-9abc-def0-1122-334455667788",
            kguidFromString("123456789abcdef01122334455667788").description
        )
    }

    // MARK: - kguidFromStringOrNil

    func testOrNilAcceptsTheSameFormsAsTheTrappingParser() {
        for input in [
            "12345678-9abc-def0-1122-334455667788",
            "12345678-9ABC-DEF0-1122-334455667788",
            "123456789abcdef01122334455667788",
        ] {
            XCTAssertEqual("12345678-9abc-def0-1122-334455667788", kguidFromStringOrNil(input)?.description, input)
        }
    }

    func testOrNilRejectsWrongLength() {
        XCTAssertNil(kguidFromStringOrNil(""))
        XCTAssertNil(kguidFromStringOrNil("12345678-9abc-def0-1122-3344556677"))
        XCTAssertNil(kguidFromStringOrNil("12345678-9abc-def0-1122-33445566778899"))
    }

    func testOrNilRejectsNonHexCharacters() {
        XCTAssertNil(kguidFromStringOrNil("12345678-9abc-def0-1122-33445566778g"))
        XCTAssertNil(kguidFromStringOrNil("not-a-guid-at-all-nope-nopenopenope"))
    }
}
