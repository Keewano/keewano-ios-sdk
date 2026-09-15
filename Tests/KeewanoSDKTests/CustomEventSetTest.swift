import XCTest
@testable import KeewanoSDK

/// Guards the persisted custom-event-set format (local `.map.gz` file) against regressions.
/// The file is local-only, so `KStorage` writes it as a property list rather than a `.kwub` frame.
final class CustomEventSetTest: XCTestCase {

    func testCustomEventSetRoundTripsThroughKStorage() throws {
        // version deliberately > Int32.max to exercise the uint32 handling.
        let gzip: [UInt8] = [0x1F, 0x8B, 0x08, 0x00, 0x01, 0x02, 0x03, 0x04, 0x05]
        let set = CustomEventSet(version: 3_202_169_926, eventCount: 5, gzipData: gzip)

        let path = FileManager.default.temporaryDirectory
            .appendingPathComponent("keewano-ce-\(UUID().uuidString).map.gz").path
        defer { try? FileManager.default.removeItem(atPath: path) }

        KStorage.saveCustomEventSetToFile(path, set)
        let loaded = KStorage.loadCustomEventSetFromFile(path)

        XCTAssertNotNil(loaded)
        XCTAssertEqual(3_202_169_926, loaded!.version)
        XCTAssertEqual(5, loaded!.eventCount)
        XCTAssertEqual(gzip, loaded!.gzipData)
    }

    func testLoadingAMissingFileReturnsNil() {
        XCTAssertNil(KStorage.loadCustomEventSetFromFile("/no/such/dir/123.map.gz"))
    }

    /// A truncated file must read as "nothing saved", so the send path re-registers the set rather
    /// than uploading a half-decoded mapping.
    func testATruncatedCustomEventSetFileReadsAsNil() throws {
        let path = FileManager.default.temporaryDirectory
            .appendingPathComponent("keewano-ce-\(UUID().uuidString).map.gz").path
        defer { try? FileManager.default.removeItem(atPath: path) }

        KStorage.saveCustomEventSetToFile(path, CustomEventSet(version: 7, eventCount: 1, gzipData: [1, 2, 3]))
        let good = try Data(contentsOf: URL(fileURLWithPath: path))
        try good.prefix(good.count / 2).write(to: URL(fileURLWithPath: path))

        XCTAssertNil(KStorage.loadCustomEventSetFromFile(path))
    }
}
