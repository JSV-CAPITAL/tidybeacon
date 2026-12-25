import Foundation
import XCTest
@testable import CoveCore

final class IgnoreListTests: XCTestCase {
    private let folder = URL(filePath: "/Users/example/Downloads/Keep", directoryHint: .isDirectory)

    func testExclusionProtectsSubtreeAndBlocksMovingAncestorsOnlyAsAWhole() {
        var list = IgnoreList()
        let parent = folder.deletingLastPathComponent()
        let child = folder.appending(path: "photos/item.jpg")
        let sibling = parent.appending(path: "Keeper")
        list.insert(folder)
        XCTAssertTrue(list.contains(folder))
        XCTAssertTrue(list.contains(child))
        XCTAssertTrue(list.overlaps(child))
        XCTAssertFalse(list.contains(parent))
        XCTAssertTrue(list.overlaps(parent))
        XCTAssertFalse(list.contains(sibling))
        XCTAssertFalse(list.overlaps(sibling))
        list.insert(child)
        list.remove(folder)
        XCTAssertFalse(list.contains(folder))
        XCTAssertTrue(list.contains(child))
        XCTAssertTrue(list.overlaps(folder))
        list.remove(child)
        XCTAssertEqual(list, IgnoreList())
    }

    func testStoredPathsRoundTripAndDeduplicateCaseAndUnicodeVariants() {
        var list = IgnoreList()
        let original = folder.appending(path: "Café #1%.txt")
        let alias = folder.appending(path: "CAFE\u{301} #1%.TXT")
        list.insert(original)
        list.insert(alias)
        var stored: [Any] = list.paths
        stored.append(false)
        let restored = IgnoreList(paths: stored)
        XCTAssertEqual(restored, list)
        XCTAssertEqual(restored.urls.map(\.path), [original.path])
        XCTAssertTrue(restored.contains(alias))
        list.remove(alias)
        XCTAssertTrue(list.urls.isEmpty)
    }

    func testRejectsRelativeTraversalRemoteAndRootRules() throws {
        var list = IgnoreList(paths: ["", "relative/file", "/", "/Users/example/../other"])
        for text in ["https://example.org/Downloads", "file://server/share", "file:///Users/./Documents",
                     "file:///Users/Downloads?query", "file:///Users/Downloads#fragment"] {
            list.insert(try XCTUnwrap(URL(string: text)))
        }
        XCTAssertEqual(list, IgnoreList())
    }
}
