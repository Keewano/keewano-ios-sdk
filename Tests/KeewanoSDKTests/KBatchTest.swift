import XCTest
@testable import KeewanoSDK

/// Default-state tests for `KBatch`.
final class KBatchTest: XCTestCase {

    func testNewBatchHasEmptyDataAndDefaultMetadata() {
        let install = KGuid.newGuid()
        let user = KGuid.newGuid()
        let ds = KGuid.newGuid()
        let b = KBatch(installId: install, userId: user, dataSessionId: ds)

        XCTAssertEqual(install, b.installId)
        XCTAssertEqual(user, b.userId)
        XCTAssertEqual(ds, b.dataSessionId)
        XCTAssertEqual(0, b.data.length)
        XCTAssertTrue(b.cutPositions.isEmpty)
        XCTAssertEqual(0, b.batchNum)
        XCTAssertEqual(0, b.customEventsVersion)
        XCTAssertEqual(0, b.batchStartTime)
        XCTAssertEqual(0, b.batchEndTime)
        XCTAssertEqual(KSerializer.CURRENT_BATCH_VERSION, b.batchVersion)
    }
}
