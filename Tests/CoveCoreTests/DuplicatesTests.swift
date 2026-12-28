import Foundation
import XCTest
@testable import CoveCore

final class DuplicatesTests: XCTestCase {

    private func file(_ directory: URL, _ name: String, _ data: Data, age: TimeInterval = 60) throws -> FileItem {
        let url = directory.appendingPathComponent(name)
        try data.write(to: url)
        let stamp = Date(timeIntervalSince1970: 1_700_000_000 - age)
        try FileManager.default.setAttributes([.modificationDate: stamp], ofItemAtPath: url.path)
        return try XCTUnwrap(FileItem.capture(url))
    }

    func testLargeCandidatesNeedWholeFileEqualityEvenWhenBothEndsMatch() throws {
        let root = try fixture()
        var data = Data(repeating: 33, count: 4 * 1024 * 1024)
        let copy = try file(root, "a", data)
        let same = try file(root, "b", data)
        data[data.count / 2] = 88
        let middle = try file(root, "middle", data)
        data[0] = 9
        let front = try file(root, "front", data)
        data[data.count - 1] = 11
        let back = try file(root, "back", data)
        let missing = try file(root, "gone", data)
        try FileManager.default.removeItem(at: missing.url)
        let result = try Duplicates.find(in: [copy, same, middle, front, back, missing])
        XCTAssertEqual(result.groups, [[copy, same]])
        XCTAssertEqual(result.skipped, 1)
    }

    func testGroupsByContentAndOrdersBySavingsThenAgeAndPath() throws {
        let dir = try fixture()
        let small = Data("abcd".utf8)
        let large = Data("123456".utf8)
        let a = try file(dir, "a", small)
        let b = try file(dir, "b", small)
        let c = try file(dir, "c", small, age: 120)
        let d = try file(dir, "d", large)
        let e = try file(dir, "e", large)
        let other = try file(dir, "other", Data("abce".utf8))
        let result = try Duplicates.find(in: [e, b, a, d, other, c, a])
        XCTAssertEqual(result.groups, [[c, a, b], [d, e]])
        XCTAssertEqual(result.skipped, 0)
        XCTAssertFalse(try Duplicates.identical(a, a))
    }

    func testComparesFinalPartialBlock() throws {
        let dir = try fixture()
        let bytes = Data(repeating: 42, count: 524_289)
        let a = try file(dir, "a", bytes)
        let b = try file(dir, "b", bytes)
        var changed = bytes
        changed[changed.count - 1] = 0
        let c = try file(dir, "c", changed)
        XCTAssertTrue(try Duplicates.identical(a, b))
        XCTAssertFalse(try Duplicates.identical(a, c))
        XCTAssertEqual(try Duplicates.find(in: [c, b, a]).groups, [[a, b]])
    }

    func testStaleAndSymlinkedFilesAreSkippedIndependently() throws {
        let dir = try fixture()
        let payload = Data("unchanged".utf8)
        let a = try file(dir, "a", payload)
        let b = try file(dir, "b", payload)
        let c = try file(dir, "c", payload)
        let d = try file(dir, "d", payload)
        try Data("different".utf8).write(to: c.url)
        try FileManager.default.removeItem(at: d.url)
        try FileManager.default.createSymbolicLink(at: d.url, withDestinationURL: a.url)
        XCTAssertFalse(try Duplicates.identical(a, d))
        let result = try Duplicates.find(in: [d, a, b, c])
        XCTAssertEqual(result.groups, [[a, b]])
        XCTAssertEqual(result.skipped, 2)
    }
}
