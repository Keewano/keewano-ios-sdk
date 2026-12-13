import XCTest
@testable import KeewanoSDK

/// Predefined event IDs are a permanent backend contract; this test pins representative values so
/// an accidental renumbering fails the build.
final class KEventsTest: XCTestCase {

    func testCustomEventRangeBoundaryIs2500() {
        XCTAssertEqual(2500, KEvents.CUSTOM_EVENT_ID_MIN)
    }

    func testRepresentativePredefinedIdsAreUnchanged() {
        XCTAssertEqual(2, KEvents.APP_LAUNCH)
        XCTAssertEqual(3, KEvents.SESSION_START)
        XCTAssertEqual(13, KEvents.ERROR_MSG)
        XCTAssertEqual(14, KEvents.LOW_MEM_WARNING)
        XCTAssertEqual(20, KEvents.BUTTON_CLICK)
        XCTAssertEqual(25, KEvents.DAY_SINCE_REGISTRATION_STARTED)
        XCTAssertEqual(28, KEvents.APP_PAUSE)
        XCTAssertEqual(29, KEvents.APP_RESUME)
        XCTAssertEqual(34, KEvents.PLATFORM)
        XCTAssertEqual(38, KEvents.USER_ID_ASSIGNED)
        XCTAssertEqual(77, KEvents.PRE_SDK_REGISTRATION_DATE)
        XCTAssertEqual(79, KEvents.AD_OFFERED_TYPE)
    }

    func testPredefinedIdsSitBelowTheCustomRange() {
        XCTAssertTrue(KEvents.AD_OFFERED_TYPE < KEvents.CUSTOM_EVENT_ID_MIN)
    }
}
