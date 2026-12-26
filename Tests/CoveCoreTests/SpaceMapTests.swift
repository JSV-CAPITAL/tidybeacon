import Foundation
import XCTest
@testable import CoveCore

final class SpaceMapTests: XCTestCase {
    private func map(_ sizes: [Int64]) -> SpaceMap {
        SpaceMap(sizes.enumerated().map { index, size in
            SpaceEntry(id: URL(filePath: "/sample/\(index)"), folder: index == 0, allocated: size, count: 1)
        })
    }

    func testTilesFillBothOrientationsWithoutOverlapAndTrackAllocatedBytes() {
        let layout = map([61, 30, 12, 11, 7, 4, 3, 2])
        XCTAssertEqual(layout.total, 130)
        for size in [CGSize(width: 890, height: 377), CGSize(width: 210, height: 535)] {
            let tiles = layout.tiles(in: size)
            XCTAssertEqual(tiles.map(\.id), Array(0..<8))
            for tile in tiles {
                let rect = tile.frame
                XCTAssertGreaterThanOrEqual(rect.minX, 0)
                XCTAssertGreaterThanOrEqual(rect.minY, 0)
                XCTAssertLessThanOrEqual(rect.maxX, size.width + 1e-8)
                XCTAssertLessThanOrEqual(rect.maxY, size.height + 1e-8)
                XCTAssertEqual(rect.width * rect.height / (size.width * size.height),
                               CGFloat(tile.allocated) / CGFloat(layout.total), accuracy: 1e-8)
                for earlier in tiles.prefix(tile.id) {
                    XCTAssertFalse(rect.insetBy(dx: 1e-8, dy: 1e-8).intersects(earlier.frame))
                }
            }
        }
    }

    func testLongTailSharesOneTileAndEveryByteIsCountedOnce() {
        let size = CGSize(width: 800, height: 400)
        let layout = map([1000] + Array(repeating: 1, count: 1000))
        let tiles = layout.tiles(in: size)
        XCTAssertEqual(tiles.count, 12)
        XCTAssertEqual(tiles.last?.count, 990)
        XCTAssertEqual(tiles.last?.allocated, 990)
        XCTAssertEqual(tiles.reduce(0) { $0 + $1.allocated }, 2000)
        XCTAssertTrue(map(Array(repeating: 2, count: 12)).tiles(in: size).allSatisfy { $0.count == 1 })
    }

    func testEmptySparseAndHighlySkewedMaps() {
        let size = CGSize(width: 600, height: 245)
        XCTAssertTrue(map([]).tiles(in: size).isEmpty)
        XCTAssertTrue(map([0, 0]).tiles(in: size).isEmpty)
        XCTAssertTrue(map([1]).tiles(in: .zero).isEmpty)
        XCTAssertEqual(map([9, 0, 0]).tiles(in: size).map(\.frame), [CGRect(origin: .zero, size: size)])
        let tiles = map([Int64.max - 2, 1, 1]).tiles(in: size)
        XCTAssertEqual(tiles.map(\.allocated), [Int64.max - 2, 1, 1])
        XCTAssertTrue(tiles.allSatisfy { $0.frame.width.isFinite && $0.frame.height.isFinite &&
            $0.frame.width >= 0 && $0.frame.height >= 0 })
    }
}
