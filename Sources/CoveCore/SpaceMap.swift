import Foundation

/// A proportional map of the size-sorted entries in one folder.
public struct SpaceMap: Sendable {
    public struct Tile: Identifiable, Sendable {
        public let id: Int
        public let frame: CGRect
        public let allocated: Int64
        public let count: Int
    }

    public let total: Int64
    private let amounts: [Int64]
    private let count: Int

    public init(_ entries: [SpaceEntry]) {
        total = entries.reduce(0) { $0 + $1.allocated }
        count = entries.count
        // Keep resizing independent of the directory size. The final tile represents the tail.
        var values = entries.prefix(12).map(\.allocated)
        if entries.count > values.count {
            values.removeLast()
            values.append(total - values.reduce(0, +))
        }
        amounts = values
    }

    public func tiles(in size: CGSize) -> [Tile] {
        guard total > 0, size.width.isFinite, size.height.isFinite, size.width > 0, size.height > 0 else { return [] }
        var result = [Tile]()
        func split(_ items: ArraySlice<Int64>, sum: Int64, box: CGRect) {
            guard sum > 0 else { return }
            if items.count == 1 {
                let i = items.startIndex
                result.append(Tile(id: i, frame: box, allocated: sum, count: i == amounts.count - 1 ? count - i : 1))
                return
            }
            // Bisect the longest edge at the item boundary nearest half the allocated space.
            var middle = items.startIndex + 1
            var left = items[items.startIndex]
            while middle < items.endIndex - 1 {
                let next = left + items[middle]
                guard abs(next - (sum - next)) < abs(left - (sum - left)) else { break }
                left = next
                middle += 1
            }
            let horizontal = box.width >= box.height
            let length = horizontal ? box.width : box.height
            let distance = length * (CGFloat(left) / CGFloat(sum))
            let (first, second) = box.divided(atDistance: distance, from: horizontal ? .minXEdge : .minYEdge)
            split(items[..<middle], sum: left, box: first)
            split(items[middle...], sum: sum - left, box: second)
        }
        split(amounts[...], sum: total, box: CGRect(origin: .zero, size: size))
        return result
    }
}
