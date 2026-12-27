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
