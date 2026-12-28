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

    private func attribute(_ name: String, _ value: Data, on file: FileItem) throws {
        try value.withUnsafeBytes {
            guard setxattr(file.url.path, name, $0.baseAddress, $0.count, 0, XATTR_NOFOLLOW) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
        }
    }

    func testFolderPreferenceAppliesAcrossScansWithoutExpandingScopeOrSelectingKeepers() throws {
        let home = try fixture()
        let root = home.appending(path: "Documents", directoryHint: .isDirectory)
        let preferred = root.appending(path: "Work", directoryHint: .isDirectory)
        let child = preferred.appending(path: "Archive", directoryHint: .isDirectory)
        let sibling = root.appending(path: "Work Copy", directoryHint: .isDirectory)
        for directory in [child, sibling] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        let oldest = try file(sibling, "first")
        let kept = try file(child, "original", date: 20)
        let latest = try file(preferred, "revision", date: 30)
        let rule = CopySelection.preferred(preferred)
        let scanner = CoveCore.Scanner(home: home)
        let group = try XCTUnwrap(scanner.scan(.duplicates(root)).groups.first)
        XCTAssertEqual(rule.keeper(in: group), kept)
        XCTAssertEqual(rule.select(in: [group], addingTo: [:]), [oldest.url: oldest.allocated, latest.url: latest.allocated])
        XCTAssertEqual(rule.reason(for: kept), "Preferred folder · oldest there")
        let fallback = CopySelection.preferred(home.appending(path: "Other"))
        XCTAssertEqual(fallback.keeper(in: group), oldest)
        XCTAssertEqual(fallback.reason(for: oldest), "Outside preferred folder · oldest")
        XCTAssertEqual(try JSONDecoder().decode(CopySelection.self, from: JSONEncoder().encode(rule)), rule)
        let onlySibling = try scanner.smartScan(fileFolders: [sibling], copySelection: rule)
        XCTAssertEqual(onlySibling.files?.files, [oldest])
        for (policy, expected) in [(rule, kept), (.oldest, oldest), (.newest, latest)] {
            let scan = try scanner.smartScan(fileFolders: [root], copySelection: policy)
            XCTAssertEqual(scan.duplicates?.copySelection, policy)
            let cleanup = try SmartCleanup(smart: scan, browsers: [], mail: [])
            let items = cleanup.sections.flatMap(\.items)
            XCTAssertEqual(items.count, 2)
            XCTAssertTrue(items.allSatisfy { $0.keeper == expected })
            XCTAssertNil(cleanup.plan(selecting: [expected.url]))
            let plan = try XCTUnwrap(TrashPlan(smart: scan, selection: Set(items.map(\.url))))
            XCTAssertTrue(plan.keepers.values.allSatisfy { $0 == expected })
        }
    }

    func testDistinctFinderTagsProtectEntireGroupFromAllDuplicateAndUnifiedSelections() throws {
        let home = try fixture()
        let downloads = home.appending(path: "Downloads", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: downloads, withIntermediateDirectories: false)
        let first = try file(downloads, "original")
        let second = try file(downloads, "copy")
        let tagged = try file(downloads, "tagged")
        let tags = try PropertyListSerialization.data(fromPropertyList: ["Important\n6"], format: .binary, options: 0)
        try attribute("com.apple.metadata:_kMDItemUserTags", tags, on: tagged)
        let scanner = CoveCore.Scanner(home: home)
        let report = try scanner.scan(.duplicates(downloads))
        let group = try XCTUnwrap(report.groups.first)
        XCTAssertEqual(group.copyProtection, .different)
        var picks = CopySelection.oldest.select(in: [group], addingTo: [:])
        CopySelection.keepOnly(first, in: group, selection: &picks)
        XCTAssertTrue(picks.isEmpty)
        XCTAssertEqual(CopySelection.newest.savings(in: group), 0)
        XCTAssertNil(TrashPlan(report: report, selection: [second.url]))
        XCTAssertNil(TrashPlan(report: report, selection: [tagged.url]))
        let smart = try scanner.smartScan()
        XCTAssertNil(TrashPlan(smart: smart, selection: [second.url]))
        let cleanup = try SmartCleanup(smart: smart, browsers: [], mail: [])
        XCTAssertTrue(cleanup.sections.isEmpty)
        XCTAssertEqual(cleanup.bytes, 0)
    }

    func testResourceForksAreComparedAndRecheckedBeforeMoving() throws {
        let home = try fixture()
        let root = home.appending(path: "Documents", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        let first = try file(root, "a")
        let second = try file(root, "b")
        for item in [first, second] {
            try attribute("com.apple.ResourceFork", Data("shared".utf8), on: item)
        }
        let scanner = CoveCore.Scanner(home: home)
        let report = try scanner.scan(.duplicates(root))
        let group = try XCTUnwrap(report.groups.first)
        XCTAssertNil(group.copyProtection)
        let plan = try XCTUnwrap(TrashPlan(report: report, selection: [second.url]))
        try attribute("com.apple.ResourceFork", Data("edited".utf8), on: first)
        XCTAssertNotNil(plan.execute { _ in XCTFail("Changed fork") }.first?.failure)
        XCTAssertEqual(try Duplicates.protection(in: group.files), .unavailable)
        let changed = try XCTUnwrap(scanner.scan(.duplicates(root)).groups.first)
        XCTAssertEqual(changed.copyProtection, .different)
        XCTAssertFalse(try Duplicates.identical(changed.files[0], changed.files[1]))
    }

    func testMetadataProtectionAlsoExcludesOverlappingInstallerAndParentFolder() throws {
        let home = try fixture()
        let root = home.appending(path: "Downloads", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        let first = try file(root, "setup.dmg")
        let other = try file(root, "other")
        try attribute("org.example.fixture", Data("different".utf8), on: other)
        let scan = try CoveCore.Scanner(home: home).smartScan()
        XCTAssertEqual(scan.cleanup.groups.first?.files.first?.url, first.url)
        XCTAssertEqual(scan.duplicates?.groups.first?.copyProtection, .different)
        let cleanup = try SmartCleanup(smart: scan, browsers: [], mail: [])
        XCTAssertTrue(cleanup.sections.isEmpty)
        XCTAssertNil(cleanup.plan(selecting: [first.url]))
        let folder = ToolItem(url: root, bytes: 8192, label: "Conflicting folder")
        let combined = try SmartCleanup(smart: scan, browsers: [folder], mail: [])
        XCTAssertTrue(combined.sections.isEmpty)
        XCTAssertNil(combined.plan(selecting: [root]))
    }

    func testUnreadableMetadataNeverMakesAGroupSelectable() throws {
        let home = try fixture()
        let a = try file(home, "a")
        let b = try file(home, "b")
        try FileManager.default.removeItem(at: b.url)
        let protection = try Duplicates.protection(in: [a, b])
        XCTAssertEqual(protection, .unavailable)
        let group = Group(kind: .copies, title: "Protected", files: [a, b], copyProtection: protection)
        XCTAssertNil(CopySelection.preferred(home).keeper(in: group))
        XCTAssertTrue(CopySelection.newest.select(in: [group], addingTo: [:]).isEmpty)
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
