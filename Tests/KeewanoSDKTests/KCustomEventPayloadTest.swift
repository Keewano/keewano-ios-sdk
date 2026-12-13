import XCTest
@testable import KeewanoSDK

/// Fails the Swift 6 build if `KeewanoCustomEventSet` is not `Sendable`.
private enum GeneratedSetInSwift6 {
    static let set = KeewanoCustomEventSet(version: 1, eventCount: 0, gzipBase64: "H4sIAAAAAAAA/wMAAAAAAAAAAAA=")
}

/// Pins the `int` and `float` custom-event payloads at the ids the sample's generated reporters carry.
///
/// The Sample target is not part of the package, so the tests call the dispatcher methods
/// `KeewanoCodegen.reportCustomEvent` forwards to: `addEventInt` for `Int32` and `addEventFloat` for `Float`.
final class KCustomEventPayloadTest: XCTestCase {

    private var workDir: String!
    private var dispatcher: KEventDispatcher!

    private let ts: Int64 = 0x1122_3344  // fixed frame timestamp -> known LE bytes 44 33 22 11

    override func setUpWithError() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        workDir = url.path
        dispatcher = KEventDispatcher(
            workingDirectory: workDir,
            endpoint: "https://example.test",
            appSecret: "token",
            initialConsent: .notRequired,
            installId: KGuid.newGuid(),
            initialUserId: KGuid.empty,
            dataSessionId: KGuid.newGuid(),
            now: { [ts] in ts }
        )
    }

    override func tearDownWithError() throws {
        dispatcher.stop()
        try? FileManager.default.removeItem(atPath: workDir)
    }

    /// Little-endian uint32 of the fixed timestamp, the prefix of every event.
    private var tsLE: [UInt8] { [0x44, 0x33, 0x22, 0x11] }

    /// uint16 little-endian.
    private func u16(_ v: UInt16) -> [UInt8] { [UInt8(v & 0xFF), UInt8((v >> 8) & 0xFF)] }

    /// The `int` payload (tag 7) at the id the sample's generated `reportScoreDelta` carries (2502):
    /// a little-endian two's-complement `int32`, with both ends of the range written unchanged.
    func testGeneratedIntWrapperWritesInt32() {
        dispatcher.addEventInt(2502, -5)
        dispatcher.addEventInt(2502, Int32.min)
        dispatcher.addEventInt(2502, Int32.max)

        let (bytes, _) = dispatcher._testSnapshotInBatch()

        var expected = tsLE + u16(2502) + [0xFB, 0xFF, 0xFF, 0xFF]  // -5
        expected += tsLE + u16(2502) + [0x00, 0x00, 0x00, 0x80]  // -2147483648
        expected += tsLE + u16(2502) + [0xFF, 0xFF, 0xFF, 0x7F]  // 2147483647
        XCTAssertEqual(expected, bytes)
    }

    func testIntWrapperValueIsRangeCheckedAgainstInt32() {
        XCTAssertTrue(KeewanoSDK._testValidInt32(Int(Int32.min)))
        XCTAssertTrue(KeewanoSDK._testValidInt32(Int(Int32.max)))
        XCTAssertFalse(KeewanoSDK._testValidInt32(Int(Int32.min) - 1))
        XCTAssertFalse(KeewanoSDK._testValidInt32(Int(Int32.max) + 1))
    }

    /// The `float` payload (tag 8) at the id the sample's generated `reportDifficultyMultiplier` carries
    /// (2503), once `validFinite` has dropped NaN and infinities: an IEEE-754 little-endian `float32`.
    func testGeneratedFloatWrapperWritesFloat32() {
        dispatcher.addEventFloat(2503, 1.25)

        let (bytes, _) = dispatcher._testSnapshotInBatch()

        XCTAssertEqual(tsLE + u16(2503) + [0x00, 0x00, 0xA0, 0x3F], bytes)
    }

    /// The largest finite `float32` and a negative float are written unchanged.
    func testFloatMaximumAndNegativeFloatAreWritten() {
        dispatcher.addEventFloat(2503, Float.greatestFiniteMagnitude)
        dispatcher.addEventFloat(2503, -0.5)

        let (bytes, _) = dispatcher._testSnapshotInBatch()

        var expected = tsLE + u16(2503) + [0xFF, 0xFF, 0x7F, 0x7F]  // Float.greatestFiniteMagnitude
        expected += tsLE + u16(2503) + [0x00, 0x00, 0x00, 0xBF]  // -0.5
        XCTAssertEqual(expected, bytes)
    }
}
