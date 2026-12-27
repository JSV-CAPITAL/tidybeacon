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
