import XCTest
@testable import KeewanoSDK

/// Guards the wire format against regressions. These encodings must remain byte-compatible with the
/// backend parser.
final class BinaryFormatTest: XCTestCase {

    func testLittleEndianIntegers() {
        let b = KBuffer()
        b.writeInt32(0x01020304)
        b.writeUInt16(0x0102)
        b.writeUInt32(0xFFFFFFFF)
        XCTAssertEqual(
            [0x04, 0x03, 0x02, 0x01, 0x02, 0x01, 0xFF, 0xFF, 0xFF, 0xFF],
            b.toByteArray()
        )
    }

    func testFloatIsIEEE754LittleEndian() {
        let b = KBuffer()
        b.writeFloat(1.0)  // 0x3F800000 -> little-endian 00 00 80 3F
        XCTAssertEqual([0x00, 0x00, 0x80, 0x3F], b.toByteArray())
    }

    func testStringUses7BitLengthPrefixThenUtf8() {
        let b = KBuffer()
        b.writeString("AB")
        // length 2 (single 7-bit byte) followed by 'A','B'
        XCTAssertEqual([0x02, 0x41, 0x42], b.toByteArray())
    }

    func testLongStringUsesMultiByte7BitLengthPrefix() {
        let b = KBuffer()
        let s = String(repeating: "x", count: 200)  // 200 = 0xC8 -> LEB128: 0xC8, 0x01
        b.writeString(s)
        let out = b.toByteArray()
        XCTAssertEqual(0xC8, out[0])
        XCTAssertEqual(0x01, out[1])
        XCTAssertEqual(202, out.count)
    }

    func testBoolEncodesAs2Or1() {
        let b = KBuffer()
        b.writeRawByte(true ? 2 : 1)
        b.writeRawByte(false ? 2 : 1)
        XCTAssertEqual([2, 1], b.toByteArray())
    }

    /// The mapping `setUserId(UInt64)` performs, documented as a backend contract in
    /// `docs-internal/data-format.md`.
    func testGuidFromUInt64PlacesValueLittleEndianInLast8Bytes() {
        let g = KGuid.fromUInt64(0x0102030405060708)
        let bytes = g.toBytes()
        let expected: [UInt8] = [
            0, 0, 0, 0, 0, 0, 0, 0,
            0x08, 0x07, 0x06, 0x05, 0x04, 0x03, 0x02, 0x01,
        ]
        XCTAssertEqual(expected, bytes)
    }

    func testGuidStringRoundTripsThroughParser() {
        let original = "12345678-9abc-def0-1122-334455667788"
        let g = kguidFromString(original)
        XCTAssertEqual(original, g.description)
    }

    func testGuidToStringFormatsFirstThreeGroupsLittleEndian() {
        // Wire bytes 00 01 02 03 | 04 05 | 06 07 | 08 09 | 0a..0f
        let wire: [UInt8] = [0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15]
        let g = KGuid.fromBytes(wire)
        XCTAssertEqual("03020100-0504-0706-0809-0a0b0c0d0e0f", g.description)
    }

    /// The A/B group is one raw byte on the wire — the character's code point, not its UTF-8
    /// encoding. The two agree for ASCII and diverge above 127, which is why the group is restricted
    /// to what fits in a byte and written with `writeRawByte`.
    func testABTestGroupIsOneRawByte() {
        let b = KBuffer()
        b.writeRawByte(0x42)  // "B"
        XCTAssertEqual([0x42], b.toByteArray())

        let high = KBuffer()
        high.writeRawByte(0xE9)  // "é" (U+00E9) — one byte, not the 0xC3 0xA9 of UTF-8
        XCTAssertEqual([0xE9], high.toByteArray())
    }
}
