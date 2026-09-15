import XCTest
@testable import KeewanoSDK

/// Verifies the `K-*` header contract on the batch upload request by asserting the header assembly
/// directly, so no live server is needed.
///
/// Header lookups are case-insensitive: swift-corelibs-Foundation (Linux) canonicalizes header
/// field names to Train-Case (`K-SDK` -> `K-Sdk`), whereas Apple's Foundation preserves the exact
/// case. HTTP header names are case-insensitive by spec, so we compare that way to stay valid on
/// both platforms.
final class KNetworkTest: XCTestCase {

    private func header(_ h: [String: String], _ name: String) -> String? {
        h.first { $0.key.caseInsensitiveCompare(name) == .orderedSame }?.value
    }

    func testBatchRequestCarriesTheExpectedHeadersAndBody() throws {
        let net = KNetwork(
            baseEndpoint: "https://example.test",
            appSecret: "secret-token",
            proxyAuthBearer: "proxy-bearer"
        )

        let install = KGuid.fromUInt64(1)
        let user = KGuid.fromUInt64(2)
        let ds = KGuid.fromUInt64(3)
        let batch = KBatch(installId: install, userId: user, dataSessionId: ds)
        batch.batchNum = 5
        batch.batchStartTime = 1_000
        batch.batchEndTime = 2_000
        batch.customEventsVersion = 0
        batch.data.writeUInt16(20)
        batch.data.writeString("hi")

        let req = try XCTUnwrap(net.buildBatchRequest(batch, testUser: "qa"))
        let h = req.allHTTPHeaderFields ?? [:]

        XCTAssertEqual("https://example.test/in", req.url?.absoluteString)
        XCTAssertEqual("POST", req.httpMethod)
        XCTAssertEqual("iOS/\(KeewanoVersion.string)", header(h, "K-SDK"))
        XCTAssertEqual("secret-token", header(h, "K-Token"))
        XCTAssertEqual("Bearer proxy-bearer", header(h, "Authorization"))
        XCTAssertEqual("application/octet-stream", header(h, "Content-Type"))
        XCTAssertEqual(install.description, header(h, "K-InstallId"))
        XCTAssertEqual(user.description, header(h, "K-Uid"))
        XCTAssertEqual(ds.description, header(h, "K-DS"))
        XCTAssertEqual("5", header(h, "K-Batch"))
        XCTAssertEqual("1000", header(h, "K-BatchStartTime"))
        XCTAssertEqual("2000", header(h, "K-BatchEndTime"))
        XCTAssertEqual(String(KSerializer.CURRENT_BATCH_VERSION), header(h, "K-BatchVersion"))
        XCTAssertEqual("0", header(h, "K-CustomEventHash"))
        XCTAssertEqual("qa", header(h, "K-Tester"))
        XCTAssertEqual(batch.data.toData(), req.httpBody)
    }

    func testProxyBearerAndTesterAreOmittedWhenAbsent() throws {
        let net = KNetwork(
            baseEndpoint: "https://example.test",
            appSecret: "secret-token",
            proxyAuthBearer: nil
        )
        let batch = KBatch(installId: KGuid.empty, userId: KGuid.empty, dataSessionId: KGuid.empty)
        let req = try XCTUnwrap(net.buildBatchRequest(batch, testUser: nil))
        let h = req.allHTTPHeaderFields ?? [:]

        XCTAssertNil(header(h, "Authorization"))
        XCTAssertNil(header(h, "K-Tester"))
    }
}
