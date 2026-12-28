import Foundation
import XCTest
@testable import CoveCore

final class FolderRecoveryTests: XCTestCase {
    private let fm = FileManager.default
    private let path = "Library/Caches/Google/Chrome/Default/Cache/Cache_Data"

    private func moveCache(_ home: URL, linked: Bool = false) throws -> ActivityRecord {
        let cache = home.appending(path: path, directoryHint: .isDirectory)
        let bin = home.appending(path: ".Trash", directoryHint: .isDirectory)
        for dir in [cache.appending(path: "entries"), bin] {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        let child = cache.appending(path: "entries/.index")
        try Data(repeating: 1, count: 8192).write(to: child)
        if linked { try fm.createSymbolicLink(at: cache.appending(path: "alias"), withDestinationURL: child) }
        let storage = BrowserStorage(home: home)
        let items = try storage.scan { _ in false }.items
        let moved = storage.clean(items, isRunning: { _ in false }) { source in
            let target = bin.appending(path: "Cache_Data 2", directoryHint: .isDirectory)
            try self.fm.moveItem(at: source, to: target)
            return target
        }
        return ActivityRecord.tool(try XCTUnwrap(moved.first))
    }

    func testInterruptedFolderMoveWithChangedDescendantRemainsUncertain() async throws {
        let home = try fixture()
        try fm.createDirectory(at: home.appending(path: "Library/Application Support"), withIntermediateDirectories: true)
        let history = await ActivityHistory.load(home: home)
        let log = try history.startBatch(source: "Browser Privacy", planned: 1)
        let entry = try CleanupJournal.$current.withValue(log) { try moveCache(home) }
        let receipt = try XCTUnwrap(entry.recovery)
        try Data("changed".utf8).write(to: receipt.trashed.appending(path: "entries/.index"))
        let reopened = await ActivityHistory.load(home: home)
        XCTAssertEqual(reopened.interrupted?.review?.outcome, .uncertain)
        XCTAssertTrue(reopened.records.isEmpty)
        XCTAssertFalse(fm.fileExists(atPath: receipt.original.path))
    }

    func testFolderTicketSurvivesJournalRecoveryAndArchiveReload() async throws {
        let home = try fixture()
        try fm.createDirectory(at: home.appending(path: "Library/Application Support"), withIntermediateDirectories: true)
        let history = await ActivityHistory.load(home: home)
        let batch = try history.startBatch(source: "Browser Privacy", planned: 1)
        let record = try CleanupJournal.$current.withValue(batch) { try moveCache(home) }
        batch.record(record)
        let resumed = await ActivityHistory.load(home: home)
        XCTAssertEqual(resumed.interrupted?.recorded, 1)
        XCTAssertNil(resumed.interrupted?.review)
        let reopened = await ActivityHistory.load(home: home)
        XCTAssertNil(reopened.warning)
        let receipt = try XCTUnwrap(reopened.records.first?.recovery)
        XCTAssertTrue(receipt.isFolder)
        XCTAssertEqual(receipt.id, record.recovery?.id)
        XCTAssertEqual(receipt.trashed.lastPathComponent, "Cache_Data 2")
        let scoped = try TrashInventory(home: home, mounts: []).scan(cleanupID: record.id, history: reopened)
        XCTAssertEqual(scoped.bins.first?.items.first?.receipt?.id, receipt.id)
        XCTAssertNil(TrashDeletion(report: scoped, selection: [receipt.trashed]))
        XCTAssertNil(TrashRecovery.reopen(receipt.ticket, path: home.path + "/Library/Caches/Other", home: home))
        let items = try TrashInventory(home: home, mounts: []).scan(history: reopened).bins.flatMap(\.items)
        XCTAssertEqual(items.first?.receipt?.id, receipt.id)
        XCTAssertFalse(try XCTUnwrap(items.first).canDelete)
        try receipt.checkAndRestore(move: true, isRunning: { _ in false })
        XCTAssertEqual(try Data(contentsOf: receipt.original.appending(path: "entries/.index")), Data(repeating: 1, count: 8192))
        XCTAssertNotNil(receipt.unavailableReason(ignoring: .init()))
    }

    func testChangedDescendantOccupiedTargetBusyBrowserAndExclusionsBlockPutBack() throws {
        let home = try fixture()
        let receipt = try XCTUnwrap(moveCache(home).recovery)
        let ignored = IgnoreList(paths: [receipt.original.appending(path: "entries/.index").path])
        XCTAssertTrue(TrashRecovery.restore([receipt], ignoring: ignored)[0].failed)
        XCTAssertThrowsError(try receipt.checkAndRestore(move: false, isRunning: { $0 == "com.google.Chrome" }))
        try fm.createDirectory(at: receipt.original, withIntermediateDirectories: false)
        XCTAssertThrowsError(try receipt.checkAndRestore(move: true, isRunning: { _ in false }))
        try fm.removeItem(at: receipt.original)
        try receipt.checkAndRestore(move: false, isRunning: { _ in false })
        let child = receipt.trashed.appending(path: "entries/.index")
        try Data(repeating: 2, count: 8192).write(to: child, options: .atomic)
        XCTAssertThrowsError(try receipt.checkAndRestore(move: true, isRunning: { _ in false }))
        XCTAssertTrue(fm.fileExists(atPath: child.path))
        XCTAssertFalse(fm.fileExists(atPath: receipt.original.path))
    }

    func testLinkedCacheStillMovesWithoutClaimingRecovery() throws {
        let result = try moveCache(fixture(), linked: true)
        XCTAssertFalse(result.failed)
        XCTAssertNil(result.recovery)
    }
}
