import XCTest
@testable import KeewanoSDK

/// Encoding + buffer-management tests for `KBuffer` (complements the wire-format cases in
/// `BinaryFormatTest`).
///
/// Note: an out-of-range `setLength` is not covered here — it uses `precondition`, whose trap
/// XCTest cannot catch. The bound is still enforced at runtime.
final class KBufferTest: XCTestCase {

    func testLengthTracksWritesAndToByteArrayReturnsExactlyLengthBytes() {
        let b = KBuffer()
        XCTAssertEqual(0, b.length)
        b.writeRawByte(0xAB)
        b.writeInt32(1)
        XCTAssertEqual(5, b.length)
        XCTAssertEqual(5, b.toByteArray().count)
    }

    func testGrowsPastInitialCapacityWhilePreservingContent() {
        let b = KBuffer(initialCapacity: 4)
        let payload = (0..<1000).map { UInt8($0 & 0xFF) }
        b.writeBytes(payload)
        XCTAssertEqual(1000, b.length)
        XCTAssertEqual(payload, b.toByteArray())
    }

    func testSetLengthShrinksAndAllowsReWriting() {
        let b = KBuffer()
        b.writeInt32(0x01020304)
        b.setLength(0)
        XCTAssertEqual(0, b.length)
        b.writeUInt16(0x0102)
        XCTAssertEqual([0x02, 0x01], b.toByteArray())
    }

    func testWriteBytesWithOffsetAndCountCopiesTheRightSlice() {
        let b = KBuffer()
        b.writeBytes([9, 1, 2, 3, 9], 1, 3)
        XCTAssertEqual([1, 2, 3], b.toByteArray())
    }

    func testStringLengthPrefixIs1ByteAt127And2BytesAt128() {
        let at127 = KBuffer()
        at127.writeString(String(repeating: "x", count: 127))
        let a127 = at127.toByteArray()
        XCTAssertEqual(0x7F, a127[0])
        XCTAssertEqual(1 + 127, a127.count)

        let at128 = KBuffer()
        at128.writeString(String(repeating: "x", count: 128))
        let a128 = at128.toByteArray()
        XCTAssertEqual(0x80, a128[0])  // low 7 bits set, continuation flag
        XCTAssertEqual(0x01, a128[1])
        XCTAssertEqual(2 + 128, a128.count)
    }

    func testToDataEmitsExactlyTheWrittenBytes() {
        let b = KBuffer(initialCapacity: 2)
        b.writeBytes([10, 20, 30, 40])
        XCTAssertEqual(Data([10, 20, 30, 40]), b.toData())
    }
}
