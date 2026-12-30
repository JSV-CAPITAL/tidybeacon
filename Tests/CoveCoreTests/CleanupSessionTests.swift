import Foundation
import XCTest
@testable import CoveCore

final class CleanupSessionTests: XCTestCase {
    private let fm = FileManager.default

    private func move(_ name: String, home: URL, date: Date = .now) throws -> ActivityRecord {
        let source = home.appending(path: "Downloads/" + name)
        let bin = home.appending(path: ".Trash", directoryHint: .isDirectory)
        for dir in [source.deletingLastPathComponent(), bin, home.appending(path: "Library/Application Support")] {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        try Data(repeating: 17, count: 8192).write(to: source)
        let receipt = try XCTUnwrap(TrashRecovery.record(source, bin: bin) {
            let target = bin.appending(path: "renamed " + name)
            try self.fm.moveItem(at: $0, to: target)
            return target
        })
        return ActivityRecord(.trash, title: name, bytes: 8192, receipt: receipt, date: date)
    }

    func testVerifiedReceiptsSeparateEarlierTrashAndNeverAdvanceGoal() async throws {
        let home = try fixture()
        let started = Date.now - 10
        let old = try move("old", home: home, date: started - 100)
        let recent = try move("current", home: home)
        var history = await ActivityHistory.load(home: home)
        history = await history.adding([old])
        history = await history.adding([recent])
        let receipt = try XCTUnwrap(recent.recovery)
        let inventory = TrashInventory(home: home, mounts: [])
        let bytes = try XCTUnwrap(FileItem.capture(receipt.trashed)).allocated
        let held = try XCTUnwrap(inventory.heldInTrash(since: started, history: history, ignoring: .init()))
        XCTAssertEqual(held.sinceStart, bytes)
        XCTAssertEqual(held.earlier, try XCTUnwrap(FileItem.capture(try XCTUnwrap(old.recovery).trashed)).allocated)
        XCTAssertEqual(held.skipped, 0)
        let ignored = try inventory.heldInTrash(since: started, history: history, ignoring: .init(paths: [receipt.original.path]))
        XCTAssertEqual(ignored?.sinceStart, 0)
        XCTAssertEqual(ignored?.skipped, 1)
        let volume = UUID()
        let point = StorageTrend.Point(available: 1_000_000, total: 90_000_000_000, date: started)
        let goal = try XCTUnwrap(CleanupGoal(amount: bytes, start: point, volume: volume))
        XCTAssertEqual(goal.remaining(at: point, volume: volume), bytes)
        try Data("replacement".utf8).write(to: receipt.trashed, options: .atomic)
        let changed = try inventory.heldInTrash(since: started, history: history, ignoring: .init())
        XCTAssertEqual(changed?.sinceStart, 0)
        XCTAssertEqual(changed?.earlier, held.earlier)
        XCTAssertEqual(changed?.skipped, 1)
    }

    func testReviewCoversOnlyRecordedSessionAndSuccessfulDeletionRetiresReceipt() async throws {
        let home = try fixture()
        let first = try move("first.txt", home: home)
        let second = try move("second.txt", home: home)
        let other = home.appending(path: ".Trash/Personal.pdf")
        try Data(repeating: 9, count: 1024).write(to: other)
        var history = await ActivityHistory.load(home: home)
        history = await history.adding([first])
        let missing = ActivityRecord(.trash, title: "No receipt")
        history = await history.adding([second, missing])
        history = await ActivityHistory.load(home: home)
        let inventory = TrashInventory(home: home, mounts: [])
        let report = try inventory.scan(cleanupID: second.id, history: history)
        let url = try XCTUnwrap(second.recovery?.trashed)
        XCTAssertEqual(report.cleanupID, second.id)
        XCTAssertEqual(report.bins.flatMap(\.items).map(\.id), [url])
        XCTAssertEqual(report.bins.first?.skipped, 1)
        XCTAssertTrue(try inventory.scan(cleanupID: UUID(), history: history).bins.flatMap(\.items).isEmpty)
        XCTAssertNil(TrashDeletion(report: report, selection: [url, other]))
        let plan = try XCTUnwrap(TrashDeletion(report: report, selection: [url]))
        XCTAssertEqual(plan.cleanupID, second.id)
        let operations = plan.execute(ignoring: .init(), journal: try deletionJournal(home, for: plan), shouldStop: { false }, progress: { _, _ in })
        XCTAssertFalse(try XCTUnwrap(operations.first).failed)
        XCTAssertEqual(operations.first?.deletedID, second.recovery?.id)
        history = await history.adding(operations)
        history = await ActivityHistory.load(home: home)
        XCTAssertNil(history.warning)
        XCTAssertEqual(history.outstandingMoves(in: second.id).map(\.id), [missing.id])
        XCTAssertEqual(try history.recoverable(cleanupID: nil, ignoring: .init()).map(\.id), [first.id])
        XCTAssertFalse(fm.fileExists(atPath: url.path))
        XCTAssertTrue(fm.fileExists(atPath: other.path))
        XCTAssertTrue(fm.fileExists(atPath: try XCTUnwrap(first.recovery).trashed.path))
    }

    func testReplacedAndIgnoredItemsNeverQualifyAndFailureDoesNotRetireReceipt() async throws {
        let home = try fixture()
        let record = try move("One.txt", home: home)
        let receipt = try XCTUnwrap(record.recovery)
        let inventory = TrashInventory(home: home, mounts: [])
        var history = await ActivityHistory.load(home: home)
        history = await history.adding([record])
        let ignored = IgnoreList(paths: [receipt.original.path])
        let blocked = try inventory.scan(cleanupID: record.id, history: history, ignoring: ignored)
        XCTAssertTrue(blocked.bins.flatMap(\.items).isEmpty)
        let report = try inventory.scan(cleanupID: record.id, history: history)
        let plan = try XCTUnwrap(TrashDeletion(report: report, selection: [receipt.trashed]))
        let replacement = Data(repeating: 9, count: 8192)
        try replacement.write(to: receipt.trashed, options: .atomic)
        let results = plan.execute(ignoring: .init(), journal: try deletionJournal(home, for: plan), shouldStop: { false }, progress: { _, _ in })
        XCTAssertTrue(try XCTUnwrap(results.first).failed)
        XCTAssertNil(results.first?.deletedID)
        history = await history.adding(results)
        XCTAssertEqual(history.outstandingMoves(in: record.id).count, 1)
        XCTAssertTrue(try inventory.scan(cleanupID: record.id, history: history).bins.flatMap(\.items).isEmpty)
        XCTAssertEqual(try Data(contentsOf: receipt.trashed), replacement)
    }

    func testEarlierIgnoredLocationFollowsFileThroughFinderRenameAndAnotherCleanup() async throws {
        let home = try fixture()
        let first = try move("First.txt", home: home)
        let prior = try XCTUnwrap(first.recovery)
        let renamed = home.appending(path: "Downloads/Renamed.txt")
        try fm.moveItem(at: prior.trashed, to: renamed)
        let bin = prior.trashed.deletingLastPathComponent()
        let second = try XCTUnwrap(TrashRecovery.record(renamed, bin: bin) { source in
            let target = bin.appending(path: source.lastPathComponent)
            try self.fm.moveItem(at: source, to: target)
            return target
        })
        var history = await ActivityHistory.load(home: home)
        history = await history.adding([first])
        let latest = ActivityRecord(.trash, title: "Renamed", receipt: second, date: .now - 86_401)
        history = await history.adding([latest])
        let ignore = IgnoreList(paths: [prior.original.path])
        let inventory = TrashInventory(home: home, mounts: [])
        let report = try inventory.scan(cleanupID: latest.id, history: history)
        let plan = try XCTUnwrap(TrashDeletion(report: report, selection: [second.trashed]))
        XCTAssertTrue(plan.conflicts(with: ignore))
        XCTAssertTrue(try inventory.scan(ignoring: ignore, history: history).bins.flatMap(\.items).isEmpty)
        XCTAssertTrue(try inventory.scan(cleanupID: latest.id, history: history, ignoring: ignore).bins.flatMap(\.items).isEmpty)
        XCTAssertNil(try inventory.pastCleanupBytes(history: history, ignoring: ignore, now: .now))
        XCTAssertTrue(fm.fileExists(atPath: second.trashed.path))
    }

    func testReminderUsesOnlyVerifiedOlderReceiptsAndHonorsPutBack() async throws {
        let home = try fixture()
        let now = Date()
        let older = try move("Yesterday", home: home, date: now - 86_401)
        let fresh = try move("Today", home: home, date: now)
        let inventory = TrashInventory(home: home, mounts: [])
        let item = try XCTUnwrap(older.recovery)
        var history = await ActivityHistory.load(home: home)
        history = await history.adding([older])
        history = await history.adding([fresh])
        let actual = try XCTUnwrap(FileItem.capture(item.trashed)).allocated
        XCTAssertEqual(try inventory.pastCleanupBytes(history: history, ignoring: .init(), now: now), actual)
        XCTAssertNil(try inventory.reminderBytes(history: history, ignoring: .init(), now: now))
        XCTAssertNil(try inventory.pastCleanupBytes(history: history, ignoring: .init(paths: [item.original.path]), now: now))
        let undo = TrashRecovery.restore([item], ignoring: .init())
        let session = try XCTUnwrap(CleanupSession(results: [older], goal: 120, before: nil, after: nil))
        XCTAssertTrue(session.covers([item], in: history))
        XCTAssertFalse(session.covers([item, try XCTUnwrap(fresh.recovery)], in: history))
        XCTAssertFalse(session.covers([], in: history))
        history = await history.adding(undo)
        XCTAssertFalse(session.covers([item], in: history))
        XCTAssertTrue(history.outstandingMoves(in: older.id).isEmpty)
        XCTAssertNil(try inventory.pastCleanupBytes(history: history, ignoring: .init(), now: now))
        XCTAssertEqual(HealthDestination(notification: "diskcove.trashReminder", incident: nil), .recovery)
    }

    func testMeasuredSpaceChangesRemainRelativeToStart() throws {
        let start = StorageTrend.Point(available: 250, total: 1000)
        let record = ActivityRecord(.trash, title: "File", bytes: 500)
        var session = try XCTUnwrap(CleanupSession(results: [record], goal: 120, before: start, after: start))
        XCTAssertEqual(session.change, 0)
        session.measure(.init(available: 300, total: 1000))
        XCTAssertEqual(session.change, 50)
        session.measure(.init(available: 200, total: 1000))
        XCTAssertEqual(session.change, -50)
        session.measure(.init(available: 300, total: 1200))
        XCTAssertNil(session.change)
        XCTAssertNil(CleanupSession(results: [.init(.trash, title: "A", failure: "blocked")], goal: nil, before: start, after: nil))
    }
}
