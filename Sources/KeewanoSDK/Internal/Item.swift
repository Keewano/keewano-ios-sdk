import Foundation

/// Represents a game item (or app item) with a unique identifier and a quantity.
public struct Item: Equatable {
    /// Unique name of the item.
    public let uniqItemName: String
    /// Quantity of the item (defaults to 1).
    public let count: Int64

    public init(_ uniqItemName: String, _ count: Int64 = 1) {
        self.uniqItemName = uniqItemName
        self.count = count
    }
}
