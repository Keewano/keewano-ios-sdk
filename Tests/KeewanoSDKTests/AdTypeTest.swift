import XCTest
@testable import KeewanoSDK

/// The AdType wire values are part of the backend contract; pin them.
final class AdTypeTest: XCTestCase {

    func testWireValuesAreStable() {
        XCTAssertEqual(1, AdType.rewarded.value)
        XCTAssertEqual(2, AdType.interstitial.value)
        XCTAssertEqual(3, AdType.banner.value)
        XCTAssertEqual(4, AdType.playable.value)
        XCTAssertEqual(5, AdType.offerwall.value)
    }

    func testThereAreExactlyFiveAdTypes() {
        XCTAssertEqual(5, AdType.allCases.count)
    }
}
