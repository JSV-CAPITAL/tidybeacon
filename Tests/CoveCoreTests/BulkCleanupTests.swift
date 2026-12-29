import Foundation
import XCTest
@testable import CoveCore

final class BulkCleanupTests: XCTestCase {
    private let fm = FileManager.default

    private func selection(_ count: Int, copies: Bool = false) throws -> (URL, TrashPlan, BulkCleanup) {
        let home = try fixture()
        let folder = home.appending(path: "Downloads", directoryHint: .isDirectory)
        for dir in [folder, home.appending(path: "Library/Application Support"), home.appending(path: ".Trash")] {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        var urls = Set<URL>()
        for n in 0..<count {
            let url = folder.appending(path: "example-\(n).txt")
            try Data("file-\(n)".utf8).write(to: url)
            if copies { try fm.copyItem(at: url, to: folder.appending(path: "keep-\(n).txt")) }
            urls.insert(url)
        }
        let scan = try CoveCore.Scanner(home: home).scan(copies ? .duplicates(folder) : .downloads)
        let plan = try XCTUnwrap(TrashPlan(report: scan, selection: urls))
        return (home, plan, try BulkCleanup(groups: CleanupRetry.trash(plan, results: nil), planned: count))
    }

    private func review(_ group: CleanupRetry, _ home: URL, ignoring: IgnoreList = .init()) throws -> TrashPlan? {
        let value = try group.review(ignoring: ignoring, history: nil, applications: Applications(home: home, applications: home.appending(path: "Apps")),
                                     isRunning: { _ in false }, isKnown: { _ in false })
        guard case .trash(let plan, _) = value else { return nil }
        return plan
    }

    func testBoundsAndRestartBeyondRetryQueueLimit() async throws {
        let (home, plan, bulk) = try selection(603)
        var history = await ActivityHistory.load(home: home)
        let log = try history.startBatch(source: "Downloads", planned: 603, bulk: bulk)
        var rows = [ActivityRecord]()
        for file in plan.files where !log.shouldPause {
            let row = ActivityRecord(.trash, title: "Fixture", detail: file.url.path,
                                     failure: rows.isEmpty ? "Unavailable" : nil)
            log.record(row)
            rows.append(row)
        }
        XCTAssertEqual(rows.count, 100)
        history = await history.adding(rows, completing: log)
        XCTAssertNil(history.warning)
        history = await ActivityHistory.load(home: home)
        let saved = try XCTUnwrap(history.remaining.first)
        XCTAssertEqual(saved.completed, 99)
        XCTAssertEqual(saved.blocked, 1)
        XCTAssertEqual(saved.remaining, 503)
        XCTAssertTrue(history.cleanupRetries.isEmpty)
        let group = try XCTUnwrap(saved.groups.first)
        XCTAssertEqual(group.pages.map(\.count), [100, 100, 100, 100, 100, 3])
        XCTAssertFalse(history.containsRemaining(group))
        let page = try XCTUnwrap(group.pages.first)
        XCTAssertTrue(history.containsRemaining(page))
        XCTAssertThrowsError(try history.startBatch(source: "Activity", planned: 101, resuming: group))
        let fresh = try XCTUnwrap(review(page, home))
        XCTAssertEqual(fresh.files.count, 100)
        XCTAssertTrue(Set(rows.compactMap(\.detail)).isDisjoint(with: fresh.files.map { $0.url.path }))
        let second = try history.startBatch(source: "Activity", planned: 100, resuming: page)
        let completed = ActivityRecord(.trash, title: "File", detail: fresh.files[0].url.path)
        second.record(completed)
        history = await history.adding([completed], completing: second)
        XCTAssertFalse(history.containsRemaining(page))
        XCTAssertEqual(history.remaining.first?.remaining, 502)
        let item = try XCTUnwrap(history.remaining.first?.groups.first?.items.first)
        history = await history.dismissingRemaining(item.id)
        history = await ActivityHistory.load(home: home)
        XCTAssertEqual(history.remaining.first?.remaining, 501)
        XCTAssertEqual(history.remaining.first?.dismissed, 1)
        XCTAssertTrue(fm.fileExists(atPath: item.url.path))
        history = await history.dismissingRemaining(saved.id)
        history = await ActivityHistory.load(home: home)
        XCTAssertTrue(history.remaining.isEmpty)
        XCTAssertEqual(history.records.count, 101)
    }

    func testPendingMoveReconciledBeforeOfferingRemainingAfterCrash() async throws {
        for uncertain in [false, true] {
            let (home, plan, bulk) = try selection(3)
            var history = await ActivityHistory.load(home: home)
            let first = plan.files[0].url
            var skip = ActivityRecord(.trash, title: "Busy", detail: first.path, failure: "busy")
            skip.fileUseFailure = .inUse
            history = await history.adding([skip], retries: CleanupRetry.trash(plan, results: [skip]))
            XCTAssertEqual(history.cleanupRetries.count, 1)
            let log = try history.startBatch(source: "Downloads", planned: 3, bulk: bulk)
            let bin = home.appending(path: ".Trash", directoryHint: .isDirectory)
            let target = bin.appending(path: "renamed.txt")
            _ = try CleanupJournal.$current.withValue(log) {
                try TrashRecovery.record(first, bin: bin) { url in
                    try self.fm.moveItem(at: url, to: target)
                    return target
                }
            }
            if uncertain { try Data("unrelated".utf8).write(to: first) }
            history = await ActivityHistory.load(home: home)
            XCTAssertEqual(history.interrupted?.review?.outcome, uncertain ? .uncertain : .verified)
            history = await ActivityHistory.load(home: home)
            let saved = try XCTUnwrap(history.remaining.first)
            XCTAssertTrue(history.cleanupRetries.isEmpty)
            XCTAssertEqual(saved.uncertain, uncertain ? 1 : 0)
            XCTAssertEqual(saved.completed, uncertain ? 0 : 1)
            XCTAssertEqual(saved.remaining, 2)
            let next = try XCTUnwrap(review(XCTUnwrap(saved.groups.first), home))
            XCTAssertFalse(next.files.contains { $0.url == first })
            XCTAssertEqual(history.records.compactMap(\.recovery).count, uncertain ? 0 : 1)
            XCTAssertTrue(fm.fileExists(atPath: target.path))
        }
    }

    func testTimeoutPausesBeforeCheckingTheNextItemAndEmptyPauseSurvives() async throws {
        let (home, plan, bulk) = try selection(2)
        var history = await ActivityHistory.load(home: home)
        let log = try history.startBatch(source: "Downloads", planned: 2, bulk: bulk)
        let checks = FileUseChecks()
        FileUseChecks.$current.withValue(checks) {
            XCTAssertFalse(log.shouldPause)
            do {
                _ = try FileUseChecks.query(["--", plan.files[0].url.path], shouldStop: { false },
                                            stopOnMatch: true, timeout: .zero)
                XCTFail("Expected timeout")
            } catch { XCTAssertEqual(error as? FileUseFailure, .timedOut) }
            XCTAssertTrue(log.shouldPause)
        }
        history = await history.adding([], completing: log)
        history = await ActivityHistory.load(home: home)
        XCTAssertTrue(history.canClear)
        XCTAssertEqual(history.remaining.first?.remaining, 2)
        let page = try XCTUnwrap(history.remaining.first?.groups.first)
        let cleared = try await history.cleared()
        XCTAssertTrue(cleared.remaining.isEmpty)
        XCTAssertThrowsError(try history.startBatch(source: "Activity", planned: 2, resuming: page))
        XCTAssertTrue(plan.files.allSatisfy { fm.fileExists(atPath: $0.url.path) })
    }

    func testMissingFolderTicketAfterInterruptionDoesNotOfferRetry() async throws {
        let home = try fixture()
        try fm.createDirectory(at: home.appending(path: "Library/Application Support"), withIntermediateDirectories: true)
        let items = try ["one", "two"].map { name -> ToolItem in
            let url = home.appending(path: name, directoryHint: .isDirectory)
            try fm.createDirectory(at: url, withIntermediateDirectories: false)
            try Data("fixture".utf8).write(to: url.appending(path: "content"))
            return try XCTUnwrap(ToolItem.capture(url, label: name))
        }
        let bulk = try BulkCleanup(groups: CleanupRetry.files(.advanced, items, results: nil), planned: 2)
        let history = await ActivityHistory.load(home: home)
        let log = try history.startBatch(source: "Advanced", planned: 2, bulk: bulk)
        try log.prepareFolder(items[0])
        try fm.moveItem(at: items[0].url, to: home.appending(path: "simulated-move"))
        let recovered = await ActivityHistory.load(home: home)
        XCTAssertEqual(recovered.interrupted?.review?.outcome, .uncertain)
        XCTAssertEqual(recovered.remaining.first?.uncertain, 1)
        XCTAssertEqual(recovered.remaining.first?.groups.first?.items.map(\.url), [items[1].url])
        XCTAssertTrue(recovered.records.isEmpty)
    }

    func testChangedKeeperAndExclusionsRemoveCandidatesFromFreshReview() async throws {
        let (home, plan, bulk) = try selection(3, copies: true)
        let initial = await ActivityHistory.load(home: home)
        _ = try initial.startBatch(source: "Duplicates", planned: 3, bulk: bulk)
        let history = await ActivityHistory.load(home: home)
        let group = try XCTUnwrap(history.remaining.first?.groups.first)
        XCTAssertEqual(try review(group, home)?.files.count, 3)
        let keeper = try XCTUnwrap(plan.keepers[plan.files[0].url])
        try Data("other".utf8).write(to: keeper.url, options: .atomic)
        let ignored = IgnoreList(paths: [plan.files[1].url.path])
        let checked = try XCTUnwrap(review(group, home, ignoring: ignored))
        XCTAssertEqual(checked.files.map(\.url), [plan.files[2].url])
        let last = try XCTUnwrap(plan.keepers[plan.files[2].url])
        try Data("new".utf8).write(to: last.url, options: .atomic)
        XCTAssertNotNil(checked.execute { _ in XCTFail("Keeper changed") }.first?.failure)
        let expired = await ActivityHistory.load(home: home, now: .now + 604_801)
        XCTAssertTrue(expired.remaining.isEmpty)
    }
}
