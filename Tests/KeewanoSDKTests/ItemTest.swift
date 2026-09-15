import XCTest
@testable import KeewanoSDK

/// Tests for the public `Item` value type.
final class ItemTest: XCTestCase {

    func testCountDefaultsTo1() {
        XCTAssertEqual(1, Item("gold").count)
    }

    func testExplicitCountIsRetained() {
        let item = Item("gems", 42)
        XCTAssertEqual("gems", item.uniqItemName)
        XCTAssertEqual(42, item.count)
    }

    func testValueBasedEquality() {
        XCTAssertEqual(Item("sword", 2), Item("sword", 2))
    }
}
