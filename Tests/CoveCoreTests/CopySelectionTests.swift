import Foundation
import XCTest
@testable import CoveCore

final class CopySelectionTests: XCTestCase {
    private func file(_ home: URL, _ name: String, date: TimeInterval = 10) throws -> FileItem {
        let url = home.appending(path: name)
        try Data(repeating: 1, count: 8192).write(to: url)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: date)], ofItemAtPath: url.path)
        return try XCTUnwrap(FileItem.capture(url))
    }

    func testRetentionByModificationDateBreaksTiesByPathAndExcludesKeeperFromSavings() throws {
        let home = try fixture()
        let a = try file(home, "a")
        let b = try file(home, "b")
        let c = try file(home, "c", date: 20)
        let d = try file(home, "d", date: 20)
        let group = Group(kind: .copies, title: "Copies", files: [d, b, c, a])
        XCTAssertEqual(CopySelection.oldest.keeper(in: group), a)
        XCTAssertEqual(CopySelection.newest.keeper(in: group), c)
        XCTAssertEqual(CopySelection.oldest.savings(in: group), b.allocated + c.allocated + d.allocated)
        XCTAssertEqual(CopySelection.newest.select(in: [group], addingTo: [:]),
                       [a.url: a.allocated, b.url: b.allocated, d.url: d.allocated])
    }

    func testOnlyShownUntouchedExactGroupsAreSelected() throws {
        let home = try fixture()
        let files = try (0..<10).map { try file(home, String($0)) }
        let visible = Group(kind: .copies, title: "Shown", files: Array(files[0...1]))
        let manual = Group(kind: .copies, title: "Partial", files: Array(files[2...4]))
        let similar = Group(kind: .similar, title: "Similar", files: Array(files[5...6]))
        let single = Group(kind: .copies, title: "Single", files: [files[7]])
        let previous = [files[2].url: files[2].allocated, files[9].url: files[9].allocated]
        var next = CopySelection.oldest.select(in: [visible, manual, similar, single], addingTo: previous)
        var expected = previous
        expected[files[1].url] = files[1].allocated
        XCTAssertEqual(next, expected)
        XCTAssertEqual(CopySelection.newest.select(in: [visible], addingTo: next), expected)
        XCTAssertEqual(CopySelection.oldest.savings(in: similar), 0)
        CopySelection.keepOnly(files[5], in: similar, selection: &next)
        CopySelection.keepOnly(files[8], in: manual, selection: &next)
        XCTAssertEqual(next, expected)
    }

    func testExplicitKeeperSwapLeavesAValidPlanAndRejectsChangedKeeper() throws {
        let home = try fixture()
        let root = home.appending(path: "Folder", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        let a = try file(root, "first")
        let b = try file(root, "second", date: 20)
        let report = try CoveCore.Scanner(home: home).scan(.duplicates(root))
        let group = try XCTUnwrap(report.groups.first)
        var picks = CopySelection.oldest.select(in: report.groups, addingTo: [:])
        XCTAssertEqual(picks, [b.url: b.allocated])
        CopySelection.keepOnly(b, in: group, selection: &picks)
        XCTAssertEqual(picks, [a.url: a.allocated])
        let plan = try XCTUnwrap(TrashPlan(report: report, selection: Set(picks.keys)))
        XCTAssertEqual(plan.keepers[a.url], b)
        try Data("changed".utf8).write(to: b.url, options: .atomic)
        XCTAssertNotNil(plan.execute { _ in XCTFail("Changed keeper") }.first?.failure)
    }
}
