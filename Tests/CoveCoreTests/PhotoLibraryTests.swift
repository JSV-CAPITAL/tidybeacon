import CoreGraphics
import XCTest
@testable import CoveCore

final class PhotoLibraryTests: XCTestCase {
    func testDeletionReviewKeepsAUniqueSurvivorAndRejectsProtectedOrUnknownIDs() throws {
        let first = PhotoLibrary.Item(id: "1", name: "Photo", width: 640, height: 480)
        let second = PhotoLibrary.Item(id: "2", name: "Photo", width: 640, height: 480)
        let favorite = PhotoLibrary.Item(id: "3", name: "Photo", width: 640, height: 480, protection: "Favorite")
        let fourth = PhotoLibrary.Item(id: "4", name: "Photo", width: 640, height: 480)
        let groups = [[first, second], [favorite, fourth]]
        XCTAssertEqual(try PhotoLibrary.review(groups: groups, selected: ["4"]), [[favorite, fourth]])
        XCTAssertEqual(try PhotoLibrary.review(groups: groups, selected: ["1", "4"]), groups)
        for choice: Set<String> in [[], ["1", "2"], ["1", "2", "4"], ["3"], ["1", "missing"]] {
            XCTAssertThrowsError(try PhotoLibrary.review(groups: groups, selected: choice))
        }
        XCTAssertThrowsError(try PhotoLibrary.review(groups: [[first, first]], selected: ["1"]))
        XCTAssertThrowsError(try PhotoLibrary.review(groups: [[first, second], [first, fourth]], selected: ["1"]))
        let screen = PhotoLibrary.Item(id: "5", name: "Screen", width: 640, height: 480, isScreenshot: true)
        XCTAssertThrowsError(try PhotoLibrary.review(groups: [[first, screen]], selected: ["1"]))
    }

    func testRecheckNeedsMatchingLocalThumbnailsInEveryAffectedGroup() throws {
        let context = try XCTUnwrap(CGContext(data: nil, width: 32, height: 32, bitsPerComponent: 8,
            bytesPerRow: 32, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue))
        context.setFillColor(gray: 0, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 32, height: 32))
        context.setFillColor(gray: 1, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 16, height: 32))
        let left = try XCTUnwrap(context.makeImage())
        context.setFillColor(gray: 0, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 16, height: 32))
        context.setFillColor(gray: 1, alpha: 1)
        context.fill(CGRect(x: 16, y: 0, width: 16, height: 32))
        let right = try XCTUnwrap(context.makeImage())
        let items = (1...4).map { PhotoLibrary.Item(id: String($0), name: "Photo", width: 32, height: 32) }
        let groups = [[items[0], items[1]], [items[2], items[3]]]
        let selected: Set<String> = ["2", "3"]
        try PhotoLibrary.verifyImages(groups, selected: selected) { $0.id < "3" ? left : right }
        XCTAssertThrowsError(try PhotoLibrary.verifyImages(groups, selected: selected) { $0.id == "4" ? right : left })
        for missing in items {
            XCTAssertThrowsError(try PhotoLibrary.verifyImages(groups, selected: selected) { $0 == missing ? nil : left })
        }
    }
}
