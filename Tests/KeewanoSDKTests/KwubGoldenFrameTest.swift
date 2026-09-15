import XCTest
@testable import KeewanoSDK

/// Pins the assembled `.kwub` frame byte-for-byte.
///
/// `BinaryFormatTest` pins the primitives and `KSerializerTest` pins the round-trip, but neither
/// would notice if two fields swapped places or one changed width — a round-trip stays green as long
/// as the writer and reader change together, while the backend parser does not. This test fails on
/// any such change, which is the point: the layout is a contract with the backend, not an internal
/// detail.
///
/// Layout:
/// ```
/// int32    fourCC  = 0x57554242
/// uint32   version = 2
/// byte[16] userId          (wire bytes)
/// byte[16] dataSessionId   (wire bytes)
/// int32    batchNum
/// uint32   batchStartTime
/// uint32   batchEndTime
/// int32    dataLength
/// byte[]   data
/// uint32   customEventsVersion
/// ```
final class KwubGoldenFrameTest: XCTestCase {

    private var tmpDir: URL!

    override func setUpWithError() throws {
        tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tmpDir)
    }

    private let userIdString = "12345678-9abc-def0-1122-334455667788"
    private let sessionIdString = "aabbccdd-eeff-0011-2233-445566778899"

    private func writeGoldenBatch() throws -> [UInt8] {
        let batch = KBatch(
            installId: kguidFromString("ffffffff-ffff-ffff-ffff-ffffffffffff"),
            userId: kguidFromString(userIdString),
            dataSessionId: kguidFromString(sessionIdString)
        )
        batch.batchNum = 0x0A0B0C0D
        batch.batchStartTime = 0x11223344
        batch.batchEndTime = 0x55667788
        batch.customEventsVersion = 0xDEADBEEF
        batch.data.writeRawByte(0xAB)
        batch.data.writeRawByte(0xCD)

        let path = tmpDir.appendingPathComponent("golden.kwub").path
        XCTAssertGreaterThan(KSerializer.saveToFile(batch, path), 0)
        return [UInt8](try Data(contentsOf: URL(fileURLWithPath: path)))
    }

    func testKwubFrameLayoutIsByteExact() throws {
        let bytes = try writeGoldenBatch()

        var expected: [UInt8] = []
        expected += [0x42, 0x42, 0x55, 0x57]  // fourCC 0x57554242, LE
        expected += [0x02, 0x00, 0x00, 0x00]  // version 2
        expected += kguidFromString(userIdString).toBytes()  // userId, 16 bytes
        expected += kguidFromString(sessionIdString).toBytes()  // dataSessionId, 16 bytes
        expected += [0x0D, 0x0C, 0x0B, 0x0A]  // batchNum
        expected += [0x44, 0x33, 0x22, 0x11]  // batchStartTime
        expected += [0x88, 0x77, 0x66, 0x55]  // batchEndTime
        expected += [0x02, 0x00, 0x00, 0x00]  // dataLength = 2
        expected += [0xAB, 0xCD]  // data
        expected += [0xEF, 0xBE, 0xAD, 0xDE]  // customEventsVersion

        XCTAssertEqual(expected.count, bytes.count, "frame size changed")
        XCTAssertEqual(expected, bytes)
    }

    /// The GUID wire order is part of the frame: the first three groups are little-endian, the last
    /// two are verbatim. Spelled out here so a change to `KGuid` can't quietly redefine the frame.
    func testUserIdIsStoredInGuidWireOrder() throws {
        let bytes = try writeGoldenBatch()
        let userId = Array(bytes[8..<24])
        XCTAssertEqual(
            [
                0x78, 0x56, 0x34, 0x12,  // first group, little-endian
                0xBC, 0x9A,  // second group, little-endian
                0xF0, 0xDE,  // third group, little-endian
                0x11, 0x22, 0x33, 0x44, 0x55, 0x66, 0x77, 0x88,
            ],  // remainder, verbatim
            userId)
    }

    /// installId travels as the `K-InstallId` HTTP header, never in the file. If it ever leaked into
    /// the frame the backend would mis-parse every batch, so assert its bytes appear nowhere.
    func testInstallIdIsNotPersistedInTheFrame() throws {
        let bytes = try writeGoldenBatch()
        let installIdBytes = kguidFromString("ffffffff-ffff-ffff-ffff-ffffffffffff").toBytes()

        XCTAssertFalse(
            bytes.indices.contains { i in
                i + installIdBytes.count <= bytes.count
                    && Array(bytes[i..<(i + installIdBytes.count)]) == installIdBytes
            },
            "installId must not appear in the batch file"
        )
    }
}
