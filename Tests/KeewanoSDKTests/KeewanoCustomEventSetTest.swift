import XCTest
@testable import KeewanoSDK

/// Tests for the public `KeewanoCustomEventSet` — the value codegen emits into the app's repository
/// and passes to `KeewanoSDK.initialize(customEvents:)`.
final class KeewanoCustomEventSetTest: XCTestCase {

    /// A real gzip stream (one definitions line), base64'd — stands in for a real definitions blob.
    private let validBase64 = "H4sIAAAAAAAC/0vNS82tjM/OzMlJTbEyMjUwtCouKcrMS+cCAE406IoZAAAA"

    func testDecodesBase64Blob() {
        let set = KeewanoCustomEventSet(version: 3202169926, eventCount: 5, gzipBase64: validBase64)
        XCTAssertEqual(3202169926, set.version)
        XCTAssertEqual(5, set.eventCount)
        XCTAssertFalse(set.gzipData.isEmpty)
        // gzip magic — proves the bytes survived the round trip rather than being mangled.
        XCTAssertEqual([0x1F, 0x8B], Array(set.gzipData.prefix(2)))
    }

    /// Malformed base64 is a codegen bug the app cannot fix at runtime. It must degrade to "no custom
    /// events" rather than trapping the host app's process.
    func testMalformedBase64DegradesToNoCustomEvents() {
        let set = KeewanoCustomEventSet(version: 42, eventCount: 7, gzipBase64: "not!valid!base64!")
        XCTAssertEqual(0, set.version, "version must be forced to 0 so the SDK skips custom-event work")
        XCTAssertEqual(0, set.eventCount)
        XCTAssertTrue(set.gzipData.isEmpty)
    }

    func testEmptyBase64DegradesToNoCustomEvents() {
        let set = KeewanoCustomEventSet(version: 42, eventCount: 7, gzipBase64: "")
        XCTAssertEqual(0, set.version)
        XCTAssertTrue(set.gzipData.isEmpty)
    }

    func testRawBytesInitializerPassesThrough() {
        let set = KeewanoCustomEventSet(version: 9, eventCount: 2, gzipData: [1, 2, 3])
        XCTAssertEqual(9, set.version)
        XCTAssertEqual(2, set.eventCount)
        XCTAssertEqual([1, 2, 3], set.gzipData)
    }

    /// The public type must map onto the internal wire type the dispatcher and `KSerializer` consume.
    func testMapsOntoWireSet() {
        let wire = KeewanoCustomEventSet(version: 77, eventCount: 3, gzipData: [9, 8]).wireSet
        XCTAssertEqual(77, wire.version)
        XCTAssertEqual(3, wire.eventCount)
        XCTAssertEqual([9, 8], wire.gzipData)
    }
}
