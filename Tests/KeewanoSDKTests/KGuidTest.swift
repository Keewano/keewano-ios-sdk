import XCTest
@testable import KeewanoSDK

/// Tests for `KGuid` (.NET Guid byte/string layout). Wire specifics also covered in
/// `BinaryFormatTest`.
///
/// Note: the `fromBytes requires exactly 16 bytes` case is not covered here — it uses
/// `precondition`, whose trap XCTest cannot catch.
final class KGuidTest: XCTestCase {

    func testEmptyIsAllZeros() {
        XCTAssertEqual([UInt8](repeating: 0, count: 16), KGuid.empty.toBytes())
        XCTAssertEqual("00000000-0000-0000-0000-000000000000", KGuid.empty.description)
    }

    func testFromUInt64ZeroEqualsEmpty() {
        XCTAssertEqual(KGuid.empty, KGuid.fromUInt64(0))
    }

    func testToBytesReturnsAnIndependentCopy() {
        let wire = (0..<16).map { UInt8($0 + 1) }
        let g = KGuid.fromBytes(wire)
        var out = g.toBytes()
        out[0] = 0x7F  // mutate the returned array (value type — copy on write)
        XCTAssertEqual(wire, g.toBytes())  // internal state unchanged
    }

    func testEqualsIsValueBased() {
        let wire = (0..<16).map { UInt8($0) }
        let a = KGuid.fromBytes(wire)
        let b = KGuid.fromBytes(wire)
        XCTAssertEqual(a, b)
        XCTAssertNotEqual(a, KGuid.fromUInt64(1))
    }

    func testNewGuidProducesDistinct36CharCanonicalStrings() {
        let g1 = KGuid.newGuid()
        let g2 = KGuid.newGuid()
        XCTAssertNotEqual(g1, g2)
        let pattern = "^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$"
        XCTAssertNotNil(g1.description.range(of: pattern, options: .regularExpression))
    }

    func testStringRoundTripsThroughTheParser() {
        let g = KGuid.newGuid()
        XCTAssertEqual(g, kguidFromString(g.description))
    }

    /// `newGuid()` must produce an RFC 4122 v4 UUID byte-identical to .NET's `Guid.NewGuid()`. In the
    /// .NET mixed-endian wire layout the version nibble lands at `wire[7]` and the variant at `wire[8]`.
    func testNewGuidHasRFC4122V4VersionAndVariantBits() {
        for _ in 0..<64 {
            let bytes = KGuid.newGuid().toBytes()
            XCTAssertEqual(0x40, bytes[7] & 0xF0, "version nibble must be 4")
            XCTAssertEqual(0x80, bytes[8] & 0xC0, "variant bits must be 10")
        }
    }
}
