import XCTest
@testable import KeewanoSDK

/// Round-trip + rejection tests for the `.kwub` batch serialization in `KSerializer`.
final class KSerializerTest: XCTestCase {

    private var tmpDir: URL!

    override func setUpWithError() throws {
        tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tmpDir)
    }

    func testBatchRoundTripsThroughSaveAndLoad() {
        let install = KGuid.newGuid()
        let user = KGuid.newGuid()
        let ds = KGuid.newGuid()

        let src = KBatch(installId: install, userId: user, dataSessionId: ds)
        src.batchNum = 7
        src.batchStartTime = 1_000
        src.batchEndTime = 2_000
        src.customEventsVersion = 42
        src.data.writeUInt32(1234)
        src.data.writeUInt16(20)
        src.data.writeString("hello")
        let originalData = src.data.toByteArray()

        let path = tmpDir.appendingPathComponent("2000_7.kwub").path
        let written = KSerializer.saveToFile(src, path)
        XCTAssertGreaterThan(written, 0)
        let fileSize = (try? FileManager.default.attributesOfItem(atPath: path)[.size] as? Int) ?? -1
        XCTAssertEqual(fileSize, written)  // returned count == file size

        let dst = KBatch(installId: KGuid.empty, userId: KGuid.empty, dataSessionId: KGuid.empty)
        let read = KSerializer.loadFromFile(path, dst)

        XCTAssertGreaterThan(read, 0)
        // installId is intentionally NOT persisted in the file (it travels as an HTTP header).
        XCTAssertEqual(user, dst.userId)
        XCTAssertEqual(ds, dst.dataSessionId)
        XCTAssertEqual(7, dst.batchNum)
        XCTAssertEqual(1_000, dst.batchStartTime)
        XCTAssertEqual(2_000, dst.batchEndTime)
        XCTAssertEqual(42, dst.customEventsVersion)
        XCTAssertEqual(KSerializer.CURRENT_BATCH_VERSION, dst.batchVersion)
        XCTAssertEqual(originalData, dst.data.toByteArray())
    }

    func testRejectsAFileWithABadFourCC() throws {
        let path = tmpDir.appendingPathComponent("bad.kwub").path
        try Data([1, 2, 3, 4, 5, 6, 7, 8]).write(to: URL(fileURLWithPath: path))
        let dst = KBatch(installId: KGuid.empty, userId: KGuid.empty, dataSessionId: KGuid.empty)
        XCTAssertEqual(-1, KSerializer.loadFromFile(path, dst))
    }

    func testMissingFileReturnsMinus1() {
        let dst = KBatch(installId: KGuid.empty, userId: KGuid.empty, dataSessionId: KGuid.empty)
        XCTAssertEqual(-1, KSerializer.loadFromFile("/no/such/dir/1_0.kwub", dst))
    }

    // MARK: - Corrupt input
    //
    // A batch file is read back from disk after an arbitrary process death, so it can be truncated,
    // zero-length or otherwise damaged. Every one of these must come back as -1 (the caller then
    // deletes the file and moves the queue on) rather than throwing or yielding a half-parsed batch.

    /// Byte layout: fourCC | version | userId(16) | dataSessionId(16) | batchNum | start | end |
    /// dataLen | data | customEventsVersion.
    private enum Offset {
        static let version = 4
        static let dataLen = 4 + 4 + 16 + 16 + 4 + 4 + 4  // = 52
    }

    /// A known-good serialized batch, as raw bytes, for tests that then corrupt one field.
    private func validBatchBytes() throws -> [UInt8] {
        let src = KBatch(installId: KGuid.newGuid(), userId: KGuid.newGuid(), dataSessionId: KGuid.newGuid())
        src.batchNum = 1
        src.batchEndTime = 99
        src.data.writeString("payload")
        let path = tmpDir.appendingPathComponent("seed.kwub").path
        XCTAssertGreaterThan(KSerializer.saveToFile(src, path), 0)
        return [UInt8](try Data(contentsOf: URL(fileURLWithPath: path)))
    }

    private func writeLE32(_ bytes: inout [UInt8], _ offset: Int, _ value: UInt32) {
        for i in 0..<4 { bytes[offset + i] = UInt8((value >> (i * 8)) & 0xFF) }
    }

    private func loadResult(_ name: String, _ bytes: [UInt8]) throws -> Int {
        let path = tmpDir.appendingPathComponent(name).path
        try Data(bytes).write(to: URL(fileURLWithPath: path))
        let dst = KBatch(installId: KGuid.empty, userId: KGuid.empty, dataSessionId: KGuid.empty)
        return KSerializer.loadFromFile(path, dst)
    }

    func testRejectsAnEmptyFile() throws {
        XCTAssertEqual(-1, try loadResult("empty.kwub", []))
    }

    /// Process death mid-write, or a partially-copied file.
    func testRejectsATruncatedFile() throws {
        let bytes = try validBatchBytes()
        XCTAssertEqual(-1, try loadResult("short.kwub", Array(bytes.prefix(bytes.count - 5))))
        // Truncated inside the fixed header, before any payload.
        XCTAssertEqual(-1, try loadResult("stub.kwub", Array(bytes.prefix(10))))
    }

    /// A dataLen larger than the bytes that follow must be refused, not read past the end.
    func testRejectsDeclaredDataSizeExceedingContents() throws {
        var bytes = try validBatchBytes()
        writeLE32(&bytes, Offset.dataLen, 100_000)
        XCTAssertEqual(-1, try loadResult("bigdatalen.kwub", bytes))
    }

    /// `dataLength` is a signed `int32` on the wire, so a corrupt file can declare a *negative*
    /// payload. It must be refused like any other bad length.
    ///
    /// This is the sharpest corruption case in the format: `LEReader.readBytes` guards it only on its
    /// second check (the EOF test passes, because a negative count makes `position + count` smaller,
    /// not larger). Drop that guard and the range `position..<(position + count)` is malformed, which
    /// **traps** — an analytics SDK crashing its host over a damaged file on disk. Hence a test per
    /// boundary rather than one representative value.
    func testRejectsANegativeDeclaredDataSize() throws {
        for (name, declared) in [
            ("neg1", UInt32(bitPattern: -1)),
            ("negpayload", UInt32(bitPattern: -7)),
            ("negmin", UInt32(bitPattern: Int32.min)),
        ] {
            var bytes = try validBatchBytes()
            writeLE32(&bytes, Offset.dataLen, declared)
            XCTAssertEqual(-1, try loadResult("\(name).kwub", bytes), "dataLen \(Int32(bitPattern: declared))")
        }
    }

    /// Only version 2 has ever been written. Version 1 is not a legacy format to tolerate: accepting
    /// it meant parsing a v1 file with the v2 layout.
    func testRejectsVersion1() throws {
        var bytes = try validBatchBytes()
        writeLE32(&bytes, Offset.version, 1)
        XCTAssertEqual(-1, try loadResult("v1.kwub", bytes))
    }

    func testRejectsAnUnknownFutureVersion() throws {
        var bytes = try validBatchBytes()
        writeLE32(&bytes, Offset.version, 99)
        XCTAssertEqual(-1, try loadResult("v99.kwub", bytes))
    }

    /// Sanity check on the fixture itself: without corruption the same bytes load fine, so the
    /// rejections above are attributable to the field each test changed.
    func testTheUncorruptedFixtureStillLoads() throws {
        XCTAssertGreaterThan(try loadResult("good.kwub", try validBatchBytes()), 0)
    }
}
