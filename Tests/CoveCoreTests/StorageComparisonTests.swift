import Foundation
import XCTest
@testable import CoveCore

final class StorageComparisonTests: XCTestCase {
    private let fm = FileManager.default

    private func folder() throws -> URL {
        let home = try fixture()
        try fm.createDirectory(at: home.appending(path: "Library/Application Support"), withIntermediateDirectories: true)
        let root = home.appending(path: "Projects", directoryHint: .isDirectory)
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        return root
    }

    private func file(_ root: URL) -> URL {
        root.deletingLastPathComponent().appending(path: "Library/Application Support/DiskCove/SpaceBaseline.json")
    }

    @discardableResult
    private func write(_ root: URL, _ name: String, count: Int = 8192) throws -> FileItem {
        let url = root.appending(path: name, directoryHint: .notDirectory)
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(repeating: 65, count: count).write(to: url)
        return try XCTUnwrap(FileItem.capture(url))
    }

    private func comparison(_ root: URL, rules: IgnoreList = IgnoreList()) throws -> StorageComparison {
        var scanner = CoveCore.Scanner(home: root.deletingLastPathComponent())
        scanner.ignored = rules
        return StorageComparison(report: try scanner.scan(.space(root)), ignored: rules)
    }

    func testReviewTracksTopLevelGrowthAndLossAndForgets() async throws {
        let root = try folder()
        try write(root, "Photos/original.png")
        let old = try write(root, "old.txt")
        let first = try comparison(root)
        let initial = try await first.review()
        XCTAssertFalse(initial.hasBaseline)
        XCTAssertFalse(fm.fileExists(atPath: file(root).path))
        try await first.save(initial)
        let json = try String(contentsOf: file(root), encoding: .utf8)
        XCTAssertFalse(json.contains(root.path))
        XCTAssertFalse(json.contains("original.png"))
        XCTAssertEqual(try XCTUnwrap(metadata(file(root))).st_mode & 0o077, 0)

        try fm.removeItem(at: old.url)
        let added = try write(root, "Photos/extra.png", count: 65536)
        try write(root, ".hidden")
        let second = try comparison(root)
        let changed = try await second.review()
        XCTAssertNil(changed.message)
        XCTAssertEqual(changed.savedName, "Projects")
        XCTAssertEqual(changed.changes.map(\.id), ["Photos", "old.txt"])
        XCTAssertEqual(changed.changes.map(\.delta), [added.allocated, -old.allocated])
        XCTAssertEqual(changed.netChange, added.allocated - old.allocated)
        XCTAssertEqual(changed.changes.first?.current?.folder, true)
        XCTAssertNil(changed.changes.last?.current)
        try await second.save(changed)
        let replaced = try await second.review()
        XCTAssertTrue(replaced.changes.isEmpty)
        do { try await second.forget(changed); XCTFail("Stale review removed a newer baseline") } catch {}
        try await second.forget(replaced)
        XCTAssertFalse(fm.fileExists(atPath: file(root).path))
        XCTAssertTrue(added.isCurrent())
    }

    func testSkippedIgnoredChangedAndReplacedRootsStopComparison() async throws {
        let root = try folder()
        let item = try write(root, "note.txt")
        let original = try comparison(root)
        let initial = try await original.review()
        try await original.save(initial)
        let newRules = try await comparison(root, rules: IgnoreList(paths: [item.url.path])).review()
        XCTAssertTrue(newRules.canSave)
        XCTAssertNotNil(newRules.message)
        XCTAssertTrue(newRules.changes.isEmpty)
        let excluded = try await comparison(root, rules: IgnoreList(paths: [root.path])).review()
        XCTAssertFalse(excluded.canSave)
        var partial = try CoveCore.Scanner(home: root.deletingLastPathComponent()).scan(.space(root))
        partial.skip("Denied")
        let unavailable = try await StorageComparison(report: partial, ignored: .init()).review()
        XCTAssertFalse(unavailable.canSave)
        XCTAssertTrue(unavailable.changes.isEmpty)
        try fm.moveItem(at: root, to: root.deletingLastPathComponent().appending(path: "Previous"))
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        let stale = try await original.review()
        XCTAssertFalse(stale.canSave)
        let replacement = try comparison(root)
        let different = try await replacement.review()
        XCTAssertNotNil(different.message)
        XCTAssertTrue(different.changes.isEmpty)
        try await replacement.forget(different)
        XCTAssertFalse(fm.fileExists(atPath: file(root).path))
    }

    func testInvalidEntriesAndSymlinksCannotSupplyPaths() async throws {
        let root = try folder()
        let item = try write(root, "visible.txt")
        let scan = try comparison(root)
        let initial = try await scan.review()
        try await scan.save(initial)
        let location = file(root)
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: location)) as? [String: Any])
        for entries: [String: Int64] in [["../outside": 5], ["negative": -1], ["a": .max, "b": 1]] {
            object["entries"] = entries
            try JSONSerialization.data(withJSONObject: object).write(to: location)
            let damaged = try await scan.review()
            XCTAssertNil(damaged.savedName)
            XCTAssertTrue(damaged.hasBaseline)
            XCTAssertNotNil(damaged.message)
            XCTAssertTrue(damaged.changes.isEmpty)
        }
        let damaged = try await scan.review()
        try fm.removeItem(at: location)
        try fm.createSymbolicLink(at: location, withDestinationURL: item.url)
        do { _ = try await scan.review(); XCTFail("Read linked baseline") } catch {}
        do { try await scan.save(damaged); XCTFail("Overwrote linked baseline") } catch {}
        do { try await scan.forget(damaged); XCTFail("Removed linked baseline") } catch {}
        XCTAssertTrue(item.isCurrent())
    }
}
