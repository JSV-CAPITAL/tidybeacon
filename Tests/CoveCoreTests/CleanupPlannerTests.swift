import Foundation
import XCTest
@testable import CoveCore

final class CleanupPlannerTests: XCTestCase {
    private func example() throws -> SmartCleanup {
        let home = try fixture()
        let fm = FileManager.default
        for (relative, size) in [("Library/Caches/TestApp/a", 262144), ("Library/Logs/test.log", 16384),
                                 ("Downloads/Setup.dmg", 524288)] {
            let path = home.appending(path: relative)
            try fm.createDirectory(at: path.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(repeating: UInt8(3), count: size).write(to: path)
            try fm.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -45 * 86400)], ofItemAtPath: path.path)
        }
        let scan = try CoveCore.Scanner(home: home).smartScan()
        return try SmartCleanup(smart: scan, browsers: [], mail: [])
    }

    func testAppBreakdownAndManualPlannerChoice() throws {
        let home = try fixture()
        for (index, name) in ["Slack", "Notion"].enumerated() {
            try SignedCacheFixture.create(home, folder: name, id: name == "Slack" ? "com.tinyspeck.slackmacgap" : "notion.id", cache: false)
            let cache = home.appending(path: "Library/Application Support/\(name)/GPUCache")
            try FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true)
            for file in ["index", "data_0"] {
                try Data(repeating: 2, count: (index+1)*32768).write(to: cache.appending(path: file))
            }
        }
        let store = AdvancedStorage(home: home, now: { Date() + 45 * 86400 })
        let report = try store.scan(includeManaged: false) { _ in false }
        XCTAssertEqual(report.applications.map(\.id), ["Notion", "Slack"])
        let scan = try CoveCore.Scanner(home: home).smartScan()
        let cleanup = try SmartCleanup(smart: scan, browsers: [], mail: [], advanced: report.entries)
        let urls = Set(report.applications.flatMap(\.urls))
        XCTAssertEqual(urls.count, 2)
        XCTAssertTrue(urls.isDisjoint(with: cleanup.recommending(upTo: nil, keeping: [:]).keys))
        let goal = cleanup.review(remaining: Int64.max, selecting: [:])
        XCTAssertEqual(goal.rebuildOptions.first?.category, .advanced)
        let first = try XCTUnwrap(goal.rebuildOptions.first?.item)
        XCTAssertTrue(first.title.hasPrefix("Notion"))
        let observation = AdvancedStorage.CacheHistory(id: first.url, label: first.title, app: "Notion",
                                                       date: .now, moved: 200, restored: false, reappeared: 120)
        let ranked = try SmartCleanup(smart: scan, browsers: [], mail: [], advanced: report.entries, observations: [observation])
        let rankedGoal = ranked.review(remaining: Int64.max, selecting: [:])
        XCTAssertTrue(try XCTUnwrap(rankedGoal.rebuildOptions.first).item.title.hasPrefix("Slack"))
        XCTAssertTrue(try XCTUnwrap(ranked.sections.flatMap(\.items).first { $0.url == first.url }?.cacheAdvice).contains("reappeared"))
        XCTAssertEqual(cleanup.plan(selecting: urls)?.bytes, report.applications.reduce(0) { $0 + $1.bytes })
    }

    func testPlannerOrdersByRiskThenSizeAndStopsAtWholeFile() throws {
        let cleanup = try example()
        XCTAssertEqual(cleanup.ranked.map(\.id), [.caches, .logs, .installers])
        let first = try XCTUnwrap(cleanup.ranked.first?.items.first)
        let one = cleanup.recommending(upTo: 1, keeping: [:])
        XCTAssertEqual(one, [first.url: first.bytes])
        let both = cleanup.recommending(upTo: first.bytes + 1, keeping: one)
        XCTAssertEqual(both.count, 2)
        XCTAssertEqual(both, cleanup.recommending(upTo: nil, keeping: [:]))
        XCTAssertEqual(both, cleanup.recommending(upTo: Int64.max, keeping: [:]))
        let manual = try XCTUnwrap(cleanup.ranked.last?.items.first)
        let included = [manual.url: manual.bytes]
        XCTAssertEqual(cleanup.recommending(upTo: 1, keeping: included), included)
        let all = cleanup.recommending(upTo: cleanup.bytes, keeping: included)
        XCTAssertEqual(cleanup.plan(selecting: Set(all.keys))?.bytes, cleanup.bytes)
    }

    func testUnifiedPlanCountsOneInventoryAndSuggestsOnlyGeneratedFiles() throws {
        let home = try fixture()
        let fm = FileManager.default
        let old = Date(timeIntervalSinceNow: -120 * 86_400)
        let modules = "Library/Developer/Xcode/DerivedData/ModuleCache.noindex"
        let files = ["Library/Caches/Example/cached", "Library/Logs/test.log", "Downloads/Setup.pkg",
                     "Downloads/source.txt", "Documents/copy.txt", "Documents/memo.txt",
                     "Downloads/Old.pkg.crdownload", modules + "/object"]
        for (i, path) in files.enumerated() {
            let url = home.appending(path: path)
            try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            let index = i == 4 ? 3 : i
            try Data(repeating: UInt8(index), count: 8192 * (index + 1)).write(to: url)
            try fm.setAttributes([.modificationDate: old + Double(i)], ofItemAtPath: url.path)
        }
        try fm.setAttributes([.modificationDate: old], ofItemAtPath: home.appending(path: modules).path)
        let roots = ["Downloads", "Documents", "Documents"].map { home.appending(path: $0, directoryHint: .isDirectory) }
        let report = try CoveCore.Scanner(home: home).smartScan(fileFolders: roots)
        let advanced = try AdvancedStorage(home: home, now: { Date() + 45 * 86_400 }).scan(includeManaged: false)
        let cleanup = try SmartCleanup(smart: report, browsers: [], mail: [], advanced: advanced.entries + advanced.entries)
        let all = cleanup.sections.flatMap(\.items)
        XCTAssertEqual(Set(all.map(\.url)).count, 7)
        XCTAssertEqual(all.count, 7)
        let keeper = try XCTUnwrap(all.compactMap(\.keeper).first)
        XCTAssertEqual(keeper.url.lastPathComponent, "source.txt")
        XCTAssertNil(cleanup.plan(selecting: [keeper.url]))
        let expected = try XCTUnwrap(cleanup.plan(selecting: Set(all.map(\.url))))
        let selected = cleanup.recommending(upTo: Int64.max, keeping: [:])
        XCTAssertEqual(Set(selected.keys.map(\.lastPathComponent)), ["cached", "test.log"])
        let review = cleanup.review(remaining: expected.bytes + 100, selecting: selected)
        XCTAssertEqual(review.selected, selected.values.reduce(0, +))
        XCTAssertEqual(review.recommended, 0)
        XCTAssertEqual(review.shortfall, 100)
        XCTAssertEqual(review.manual + review.selected, expected.bytes)
        XCTAssertEqual(review.next, .xcode)
        XCTAssertEqual(review.ranked.map(\.id), [.logs, .caches, .xcode, .advanced, .installers, .largeFiles, .personalCopies])
        let busy = try SmartCleanup(smart: report, browsers: [], mail: [], xcodeBusy: true)
        XCTAssertFalse(busy.sections.contains { $0.id == .xcode || $0.id == .advanced })
    }

    func testRebuildOptionsRequireAnUnmetGoalAndNeverJoinDefaultSelections() throws {
        let home = try fixture()
        let fm = FileManager.default
        let old = Date().addingTimeInterval(-45 * 86_400)
        func folder(_ path: String, _ size: Int) throws -> URL {
            let url = home.appending(path: path, directoryHint: .isDirectory)
            try fm.createDirectory(at: url, withIntermediateDirectories: true)
            let file = url.appending(path: "artifact")
            try Data(repeating: 33, count: size).write(to: file)
            for item in [file, url] { try fm.setAttributes([.modificationDate: old], ofItemAtPath: item.path) }
            return url
        }
        _ = try folder("Library/Caches/Example", 32_768)
        let chrome = "Library/Caches/Google/Chrome/Default/"
        let small = try folder(chrome + "Cache/Cache_Data", 65_536)
        let large = try folder(chrome + "Code Cache/js", 524_288)
        _ = try folder(chrome + "Cookies", 1_048_576)
        let project = "Library/Developer/Xcode/DerivedData/Project-test"
        let product = try folder(project + "/Build/Products", 262_144)
        _ = try folder(project + "/Logs", 1_048_576)
        try Data("project".utf8).write(to: home.appending(path: project + "/info.plist"))
        let scanner = CoveCore.Scanner(home: home)
        let smart = try scanner.smartScan()
        let browser = BrowserStorage(home: home)
        let items = try browser.scan { _ in false }.items
        let cleanup = try SmartCleanup(smart: smart, browsers: items + items, mail: [])
        let base = cleanup.recommending(upTo: .max, keeping: [:])
        XCTAssertEqual(base.count, 1)
        let bytes = base.values.reduce(0, +)
        XCTAssertTrue(cleanup.review(remaining: nil, selecting: [:]).rebuildOptions.isEmpty)
        XCTAssertTrue(cleanup.review(remaining: bytes, selecting: [:]).rebuildOptions.isEmpty)
        let review = cleanup.review(remaining: bytes + 1, selecting: [:])
        XCTAssertEqual(review.rebuildOptions.map(\.id), [small, product])
        let goal = bytes + 200_000
        XCTAssertEqual(cleanup.review(remaining: goal, selecting: base).rebuildOptions.map(\.id), [product, large])
        let pick = try XCTUnwrap(review.rebuildOptions.first?.item)
        let selected = base.merging([pick.url: pick.bytes]) { _, amount in amount }
        XCTAssertTrue(cleanup.review(remaining: bytes + 1, selecting: selected).rebuildOptions.isEmpty)
        XCTAssertEqual(cleanup.review(remaining: .max, selecting: selected).rebuildOptions.map(\.id), [large, product])
        XCTAssertEqual(cleanup.plan(selecting: Set(selected.keys))?.bytes, bytes + pick.bytes)
        let busy = try SmartCleanup(smart: smart, browsers: browser.scan { _ in true }.items, mail: [], xcodeBusy: true)
        XCTAssertTrue(busy.review(remaining: .max, selecting: [:]).rebuildOptions.isEmpty)
    }

    func testReviewIgnoresForeignSelectionsAndRanksByRemainingContribution() throws {
        let cleanup = try example()
        let selected = [URL(filePath: "/unrelated"): Int64.max]
        let review = cleanup.review(remaining: 1, selecting: selected)
        XCTAssertEqual(review.selected, 0)
        XCTAssertEqual(review.recommended + review.manual, cleanup.bytes)
        XCTAssertEqual(review.next, .logs)
        XCTAssertEqual(cleanup.review(remaining: cleanup.bytes, selecting: [:]).next, .caches)
        XCTAssertNil(cleanup.review(remaining: 0, selecting: [:]).next)
    }

    func testCrossToolFolderCannotIncludeADuplicateKeeper() throws {
        let home = try fixture()
        let root = home.appending(path: "Downloads/Archive", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let original = root.appending(path: "item")
        let copy = home.appending(path: "Downloads/copy")
        for url in [original, copy] { try Data(repeating: 17, count: 16_384).write(to: url) }
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 100)], ofItemAtPath: original.path)
        let scan = try CoveCore.Scanner(home: home).smartScan()
        let folder = ToolItem(url: root, bytes: 8192, label: "Conflicting folder")
        let cleanup = try SmartCleanup(smart: scan, browsers: [folder], mail: [])
        XCTAssertEqual(cleanup.sections.map(\.id), [.copies])
        XCTAssertNil(cleanup.plan(selecting: [root, copy]))
    }

    func testSavedGoalCountsOnlyObservedSpaceAcrossReviewsAndRestarts() throws {
        let volume = UUID()
        let start = StorageTrend.Point(available: 100, total: 1_000)
        let goal = try XCTUnwrap(CleanupGoal(amount: 300, start: start, volume: volume))
        let data = try JSONEncoder().encode(goal)
        let fields = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(Set(fields.keys), ["amount", "start", "volume"])
        let resumed = try XCTUnwrap(CleanupGoal.load(data))
        XCTAssertEqual(resumed.targetFree, 400)
        for (available, unmet) in [(100, 300), (180, 220), (40, 360), (400, 0), (500, 0), (100, 300)] {
            let now = StorageTrend.Point(available: Int64(available), total: 1000)
            XCTAssertEqual(resumed.remaining(at: now, volume: volume), Int64(unmet))
        }
        XCTAssertNil(resumed.remaining(at: start, volume: UUID()))
        XCTAssertNil(resumed.remaining(at: nil, volume: volume))
        XCTAssertNil(resumed.remaining(at: .init(available: 900, total: 1500), volume: volume))
        XCTAssertNil(resumed.remaining(at: .init(available: 300, total: 1000, date: .distantPast), volume: volume))
    }

    func testCorruptOrImpossibleGoalNeverResumes() throws {
        let start = StorageTrend.Point(available: 300, total: 500)
        XCTAssertNil(CleanupGoal(amount: 1, start: start, volume: nil))
        XCTAssertNil(CleanupGoal(amount: 201, start: start, volume: UUID()))
        XCTAssertNil(CleanupGoal(amount: 0, start: start, volume: UUID()))
        XCTAssertNil(CleanupGoal.load(Data("bad".utf8)))
        let goal = try XCTUnwrap(CleanupGoal(amount: 200, start: start, volume: UUID()))
        let data = try JSONEncoder().encode(goal)
        var fields = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        fields["amount"] = Int64.max
        XCTAssertNil(CleanupGoal.load(try JSONSerialization.data(withJSONObject: fields)))
    }

    func testFreshGoalOptionsExcludeSelectionsProtectedDataAndBusyApps() throws {
        let home = try fixture()
        let fm = FileManager.default
        let goal = try XCTUnwrap(CleanupGoal(amount: 300, start: .init(available: 100, total: 1000), volume: UUID()))
        func write(_ folder: TrackedFolder, path: String, bytes: Int) throws -> URL {
            let file = folder.location(in: home).appending(path: path)
            try fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(repeating: 23, count: bytes).write(to: file)
            try fm.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1)], ofItemAtPath: file.path)
            return file
        }
        let chrome = try write(.chrome, path: "Default/Cache/Cache_Data/web", bytes: 8192)
        let installer = try write(.downloads, path: "Example.pkg", bytes: 262144)
        _ = try write(.runs, path: "managed", bytes: 512000)
        _ = try write(.xcode, path: "ModuleCache.noindex/product", bytes: 16384)
        try fm.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1)],
                             ofItemAtPath: TrackedFolder.xcode.location(in: home).appending(path: "ModuleCache.noindex").path)
        func check(_ selected: Set<URL> = [], ignored: IgnoreList = .init(), busy: Bool = false) throws -> CleanupOptions {
            try CleanupOptions(home: home, goal: goal, remaining: 300, ignoring: ignored, selected: selected,
                               history: nil, isRunning: { _ in busy }, xcodeIsBusy: { busy })
        }
        let all = try check()
        XCTAssertEqual(all.options.map(\.id), [.chrome, .xcode, .downloads])
        XCTAssertNil(all.inTrash)
        XCTAssertEqual(try check([installer], ignored: .init(paths: [chrome.path])).options.map(\.id), [.xcode])
        XCTAssertTrue(try check([installer], busy: true).options.isEmpty)
        let last = try XCTUnwrap(all.options.last)
        XCTAssertTrue(last.current(home: home, ignoring: .init()))
        let downloads = TrackedFolder.downloads.location(in: home)
        try fm.moveItem(at: downloads, to: home.appending(path: "OldDownloads"))
        try fm.createDirectory(at: downloads, withIntermediateDirectories: false)
        XCTAssertFalse(last.current(home: home, ignoring: .init()))
        XCTAssertTrue(try check(busy: true).options.isEmpty)
    }

    func testGoalRejectsInvalidAndOverflowingAmounts() {
        XCTAssertEqual(SmartCleanup.target(" 30 ", gigabytes: true), 30_000_000_000)
        XCTAssertEqual(SmartCleanup.target("200", gigabytes: false), 200_000_000)
        for text in ["0", "-1", "1.1", "", "2GB", String(Int64.max)] {
            XCTAssertNil(SmartCleanup.target(text, gigabytes: true))
        }
    }

    func testSummariesMatchComparableChecksWithoutPathsOrSelections() throws {
        let cleanup = try example()
        let now = Date()
        let source = URL(filePath: "/Users/example/PrivateFolder")
        func snapshot(_ age: Double, _ checks: [CareCheck] = [], folder: URL? = nil,
                      background: Bool = false, rules: IgnoreList = .init()) -> CleanupSnapshot {
            CleanupSnapshot(cleanup: cleanup, date: now - age, background: background, options: CareOptions(),
                            folders: [folder ?? source], rules: rules, checks: checks)
        }
        let encoded = try JSONEncoder().encode([snapshot(50), snapshot(10), snapshot(5, background: true)])
        let json = String(decoding: encoded, as: UTF8.self)
        XCTAssertFalse(json.contains("PrivateFolder"))
        XCTAssertFalse(json.contains("Setup.dmg"))
        let history = CleanupSnapshot.load(from: encoded)
        XCTAssertEqual(snapshot(0).previous(in: history)?.date, now - 10)
        XCTAssertEqual(snapshot(0).amount(.caches)?.count, 1)
        XCTAssertNil(snapshot(0, folder: source.appending(path: "more")).previous(in: history))
        XCTAssertNil(snapshot(0, rules: IgnoreList(paths: [source.path])).previous(in: history))
        let partial = snapshot(0, [CareCheck(.browser, .partial, "Busy")])
        XCTAssertNil(partial.previous(in: history))
        XCTAssertNil(partial.previous(in: history, for: .browser))
        XCTAssertEqual(partial.previous(in: history, for: .xcode)?.date, now - 10)
        XCTAssertTrue(CleanupSnapshot.load(from: Data("bad".utf8)).isEmpty)
        XCTAssertTrue(CleanupSnapshot.load(from: try JSONEncoder().encode([snapshot(2), snapshot(2)])).isEmpty)
    }

    func testGoalUsesTheVolumeChangeAndCanBeCheckedAfterTrashReview() throws {
        let start = StorageTrend.Point(available: 100, total: 1000)
        let end = StorageTrend.Point(available: 100, total: 1000)
        let result = ActivityRecord(.trash, title: "Test", bytes: 240)
        let run = CareOutcome([result], planned: 1, before: start, after: end, outstanding: [], goal: 200)
        XCTAssertEqual(run.allocation, 240)
        XCTAssertEqual(run.goal, 200)
        XCTAssertEqual(run.freeSpaceChange, 0)
        XCTAssertEqual(run.change(sinceRun: .init(available: 327, total: 1000)), 227)
        XCTAssertNil(run.change(sinceRun: .init(available: 327, total: 2000)))
        XCTAssertNil(run.change(sinceRun: nil))
    }
}
