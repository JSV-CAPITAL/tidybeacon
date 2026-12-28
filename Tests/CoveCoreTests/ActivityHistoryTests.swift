import Foundation
import XCTest
@testable import CoveCore

final class ActivityHistoryTests: XCTestCase {
    private let fm = FileManager.default
    private let contents = Data("Keep this exact content".utf8)

    private func scenario() throws -> (home: URL, item: TrashRecovery) {
        let home = try fixture()
        let bin = home.appending(path: ".Trash", directoryHint: .isDirectory)
        let source = home.appending(path: "Downloads/Report #1.pdf")
        for dir in [bin, source.deletingLastPathComponent(), home.appending(path: "Library/Application Support")] {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        try contents.write(to: source)
        let ticket = try TrashRecovery.record(source, bin: bin) {
            let target = bin.appending(path: "Report #1 2.pdf")
            try self.fm.moveItem(at: $0, to: target)
            return target
        }
        return (home, try XCTUnwrap(ticket))
    }

    private func saved(_ home: URL, _ item: TrashRecovery) async throws -> ActivityHistory {
        let history = await ActivityHistory.load(home: home)
        XCTAssertNil(history.warning)
        let result = await history.adding([ActivityRecord(.trash, title: item.original.lastPathComponent, receipt: item)])
        XCTAssertNil(result.warning)
        let reloaded = await ActivityHistory.load(home: home)
        XCTAssertNil(reloaded.warning)
        XCTAssertEqual(reloaded.records.first?.recovery?.id, item.id)
        return reloaded
    }

    private func interrupt(moved: Bool = true) async throws -> (URL, URL, URL) {
        let (home, earlier) = try scenario()
        let source = earlier.original
        let bin = earlier.trashed.deletingLastPathComponent()
        let target = bin.appending(path: "Report #1 3.pdf")
        try contents.write(to: source)
        let history = await ActivityHistory.load(home: home)
        let log = try history.startBatch(source: "Downloads", planned: 2)
        let path = home.appending(path: "Library/Application Support/DiskCove/Cleanup.jsonl")
        _ = try CleanupJournal.$current.withValue(log) {
            try TrashRecovery.record(source, bin: bin) { original in
                let data = try Data(contentsOf: path)
                let (_, entries, pending) = try CleanupJournal.decode(data)
                XCTAssertTrue(entries.isEmpty)
                XCTAssertEqual(pending?.path, source.path)
                XCTAssertNil(data.range(of: contents))
                guard moved else { return nil }
                try self.fm.moveItem(at: original, to: target)
                return target
            }
        }
        // Simulate termination during the result append.
        let handle = try FileHandle(forWritingTo: path)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data("{\"kind\":".utf8))
        try handle.close()
        return (home, source, target)
    }

    func testInterruptedMoveMatchesObjectDespiteRenameAndRequiresFreshReview() async throws {
        let (home, source, target) = try await interrupt()
        let history = await ActivityHistory.load(home: home)
        XCTAssertNil(history.warning)
        XCTAssertEqual(history.interrupted?.review?.outcome, .verified)
        XCTAssertEqual(history.interrupted?.recorded, 1)
        let receipt = try XCTUnwrap(history.records.first?.recovery)
        XCTAssertEqual(receipt.trashed, target)
        XCTAssertFalse(fm.fileExists(atPath: source.path))
        let reopened = await ActivityHistory.load(home: home)
        XCTAssertEqual(reopened.records.compactMap(\.recovery).map(\.id), [receipt.id])
        XCTAssertEqual(try RecoverySession.review(reopened, cleanupID: nil, ignoring: .init()).first?.items.first?.ready?.id, receipt.id)
        try Data("New version".utf8).write(to: source)
        XCTAssertThrowsError(try receipt.restore())
        XCTAssertEqual(try Data(contentsOf: source), Data("New version".utf8))
        XCTAssertEqual(try Data(contentsOf: target), contents)
    }

    func testUnfinishedAndUncertainMovesAreNeverReplayedOrMadeRestorable() async throws {
        let (home, original, _) = try await interrupt(moved: false)
        let untouched = await ActivityHistory.load(home: home)
        XCTAssertEqual(untouched.interrupted?.review?.outcome, .atSource)
        XCTAssertTrue(untouched.records.isEmpty)
        XCTAssertEqual(try Data(contentsOf: original), contents)
        for reason in ["changed", "linked", "ignored", "occupied", "missing", "replaced bin"] {
            let (home, source, target) = try await interrupt()
            var ignored = IgnoreList()
            switch reason {
            case "changed": try Data("modified".utf8).write(to: target)
            case "linked": try fm.linkItem(at: target, to: home.appending(path: "Other"))
            case "ignored": ignored.insert(source)
            case "occupied": try contents.write(to: source)
            case "missing": try fm.moveItem(at: target, to: home.appending(path: "Elsewhere"))
            default:
                let bin = target.deletingLastPathComponent()
                let swapped = home.appending(path: "Old")
                try fm.moveItem(at: bin, to: swapped)
                try fm.createSymbolicLink(at: bin, withDestinationURL: swapped)
            }
            let history = await ActivityHistory.load(home: home, ignoring: ignored)
            XCTAssertEqual(history.interrupted?.review?.outcome, .uncertain, reason)
            XCTAssertTrue(history.records.isEmpty, reason)
            XCTAssertEqual(fm.fileExists(atPath: source.path), reason == "occupied")
            let reopened = await ActivityHistory.load(home: home)
            XCTAssertEqual(reopened.interrupted?.review?.outcome, .uncertain)
        }
    }

    func testReplacedJournalPreventsTheMoveItself() async throws {
        let (home, earlier) = try scenario()
        let history = await ActivityHistory.load(home: home)
        let log = try history.startBatch(source: "Downloads", planned: 1)
        let path = home.appending(path: "Library/Application Support/DiskCove/Cleanup.jsonl")
        try contents.write(to: earlier.original)
        try contents.write(to: path, options: .atomic)
        XCTAssertThrowsError(try CleanupJournal.$current.withValue(log) {
            try TrashRecovery.record(earlier.original, bin: earlier.trashed.deletingLastPathComponent()) { _ in
                XCTFail("Must save pending evidence first")
                return nil
            }
        })
        XCTAssertTrue(log.failed)
        XCTAssertEqual(try Data(contentsOf: earlier.original), contents)
        XCTAssertEqual(try Data(contentsOf: path), contents)
    }

    func testInterruptedBatchRestoresOnlyRecordedResultsAndNeverReplays() async throws {
        let (home, receipt) = try scenario()
        let empty = await ActivityHistory.load(home: home)
        let batch = try empty.startBatch(source: "Downloads", planned: 3)
        XCTAssertThrowsError(try empty.startBatch(source: "Trash Review", planned: 1))
        let entry = ActivityRecord(.trash, title: receipt.original.lastPathComponent, receipt: receipt)
        batch.record(entry)
        batch.record(ActivityRecord(.trash, title: "Second", failure: "Sensitive error"))
        XCTAssertFalse(batch.failed)
        let path = home.appending(path: "Library/Application Support/DiskCove/Cleanup.jsonl")
        XCTAssertFalse(try String(contentsOf: path, encoding: .utf8).contains("Sensitive error"))
        let handle = try FileHandle(forWritingTo: path)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data("{\"id\":".utf8))
        try handle.close()
        let resumed = await ActivityHistory.load(home: home)
        XCTAssertNil(resumed.warning)
        XCTAssertEqual(resumed.interrupted?.recorded, 2)
        XCTAssertEqual(resumed.interrupted?.planned, 3)
        XCTAssertEqual(resumed.records.map(\.failed), [true, false])
        XCTAssertEqual(resumed.records.last?.recovery?.id, receipt.id)
        XCTAssertEqual(try resumed.recoverable(cleanupID: entry.id, ignoring: .init()).count, 1)
        XCTAssertTrue(fm.fileExists(atPath: receipt.trashed.path))
        XCTAssertFalse(fm.fileExists(atPath: path.path))
        let again = await ActivityHistory.load(home: home)
        XCTAssertEqual(again.records.map(\.id), resumed.records.map(\.id))
        _ = await again.acknowledgingInterruption()
        let dismissed = await ActivityHistory.load(home: home)
        XCTAssertNil(dismissed.interrupted)
        XCTAssertEqual(dismissed.records.count, 2)
    }

    func testBatchCommitAndCrashBetweenSaveAndLogRemovalAreIdempotent() async throws {
        let (home, _) = try scenario()
        let empty = await ActivityHistory.load(home: home)
        let batch = try empty.startBatch(source: "Trash Review", planned: 2)
        let record = ActivityRecord(.permanent, title: "Fixture")
        batch.record(record)
        let path = home.appending(path: "Library/Application Support/DiskCove/Cleanup.jsonl")
        let bytes = try Data(contentsOf: path)
        let finished = await empty.adding([record], completing: batch)
        XCTAssertNil(finished.warning)
        XCTAssertFalse(fm.fileExists(atPath: path.path))
        try bytes.write(to: path)
        let recovered = await ActivityHistory.load(home: home)
        XCTAssertNil(recovered.interrupted)
        XCTAssertEqual(recovered.records.map(\.id), [record.id])
        XCTAssertFalse(fm.fileExists(atPath: path.path))
        _ = try recovered.startBatch(source: "Downloads", planned: 1)
        let pending = await ActivityHistory.load(home: home)
        XCTAssertEqual(pending.interrupted?.recorded, 0)
        XCTAssertEqual(pending.records.count, 1)
    }

    func testClearGuardsAgainstUnseenJournalAndRemovesBothAfterReload() async throws {
        let (home, item) = try scenario()
        let history = try await saved(home, item)
        let batch = try history.startBatch(source: "Downloads", planned: 1)
        batch.record(ActivityRecord(.trash, title: "Example"))
        do {
            _ = try await history.cleared()
            XCTFail("Clear should require reloading the pending journal")
        } catch SupportFile.Failure.stale {}
        let folder = home.appending(path: "Library/Application Support/DiskCove")
        try contents.write(to: folder.appending(path: "Activity.json"))
        let damaged = await ActivityHistory.load(home: home)
        XCTAssertNotNil(damaged.warning)
        _ = try await damaged.cleared()
        let reopened = await ActivityHistory.load(home: home)
        XCTAssertFalse(reopened.canClear)
        XCTAssertNil(reopened.interrupted)
        XCTAssertNil(reopened.warning)
        XCTAssertFalse(fm.fileExists(atPath: folder.appending(path: "Cleanup.jsonl").path))
    }

    func testJournalRejectsReplacedDestination() async throws {
        let (home, _) = try scenario()
        let empty = await ActivityHistory.load(home: home)
        let batch = try empty.startBatch(source: "Downloads", planned: 2)
        let path = home.appending(path: "Library/Application Support/DiskCove/Cleanup.jsonl")
        try contents.write(to: path, options: .atomic)
        batch.record(ActivityRecord(.trash, title: "Do not append"))
        XCTAssertTrue(batch.failed)
        XCTAssertEqual(try Data(contentsOf: path), contents)
        let next = await ActivityHistory.load(home: home)
        XCTAssertNotNil(next.warning)
        XCTAssertThrowsError(try next.startBatch(source: "Downloads", planned: 1))
        _ = try await next.cleared()
        XCTAssertFalse(fm.fileExists(atPath: path.path))
    }

    func testPutBackAcrossSessionsAndForgetOnlyHistory() async throws {
        let (home, item) = try scenario()
        let history = try await saved(home, item)
        let ticket = try XCTUnwrap(history.records.first?.recovery)
        XCTAssertEqual(ticket.trashed, item.trashed)
        let available = await ticket.isAvailable()
        XCTAssertTrue(available)
        try ticket.restore()
        let result = await history.adding([ActivityRecord(.restore, title: "Report", receipt: ticket)])
        XCTAssertNil(result.warning)
        let after = await ActivityHistory.load(home: home)
        XCTAssertEqual(after.records.first?.restoredID, item.id)
        let original = try XCTUnwrap(after.records.last?.recovery)
        XCTAssertThrowsError(try original.restore())
        _ = try await after.cleared()
        let cleared = await ActivityHistory.load(home: home)
        XCTAssertFalse(cleared.canClear)
        XCTAssertEqual(try Data(contentsOf: item.original), contents)
    }

    func testOccupiedNameAndReplacementAfterReload() async throws {
        let (home, item) = try scenario()
        let history = try await saved(home, item)
        let ticket = try XCTUnwrap(history.records.first?.recovery)
        let replacement = Data("New content".utf8)
        try replacement.write(to: ticket.original)
        let occupied = await ticket.isAvailable()
        XCTAssertFalse(occupied)
        XCTAssertThrowsError(try ticket.restore())
        XCTAssertEqual(try Data(contentsOf: item.original), replacement)
        try fm.removeItem(at: ticket.original)
        try replacement.write(to: ticket.trashed, options: .atomic)
        let available = await ticket.isAvailable()
        XCTAssertFalse(available)
        XCTAssertThrowsError(try ticket.restore())
        _ = try await history.cleared()
        XCTAssertEqual(try Data(contentsOf: item.trashed), replacement)
    }

    func testCorruptStorageBlocksWritesAndForgedPathsAreRejected() async throws {
        let (home, item) = try scenario()
        _ = try await saved(home, item)
        let file = home.appending(path: "Library/Application Support/DiskCove/Activity.json")
        XCTAssertEqual(try XCTUnwrap(metadata(file)).st_mode & 0o777, 0o600)
        let original = try Data(contentsOf: file)
        var archive = try XCTUnwrap(JSONSerialization.jsonObject(with: original) as? [String: Any])
        var records = try XCTUnwrap(archive["records"] as? [[String: Any]])
        records[0]["detail"] = home.appending(path: "Library/LaunchAgents/Agent.plist").path
        archive["records"] = records
        for invalid in [try JSONSerialization.data(withJSONObject: archive), Data("unreadable".utf8)] {
            try invalid.write(to: file, options: .atomic)
            let loaded = await ActivityHistory.load(home: home)
            XCTAssertNotNil(loaded.warning)
            XCTAssertTrue(loaded.records.isEmpty)
            let changed = await loaded.adding([ActivityRecord(.cloud, title: "Example")])
            XCTAssertNotNil(changed.warning)
            XCTAssertEqual(try Data(contentsOf: file), invalid)
        }
        for path in ["/etc/passwd", home.path + "/Downloads/../file", home.path + "/.ssh/authorized_keys"] {
            XCTAssertNil(TrashRecovery.reopen(item.ticket, path: path, home: home))
        }
        let unsafe = TrashRecovery.Ticket(id: UUID(), name: "../other", parent: item.ticket.parent,
                                          file: item.ticket.file, size: item.ticket.size)
        XCTAssertNil(TrashRecovery.reopen(unsafe, path: item.original.path, home: home))
        XCTAssertEqual(try Data(contentsOf: item.trashed), contents)
    }

    func testHistoryExpiresButLeavesTrashAndDiagnosticTextPrivate() async throws {
        let (home, item) = try scenario()
        let history = try await saved(home, item)
        let failure = ActivityRecord(.restore, title: "Report", failure: "private diagnostic", receipt: item)
        let changed = await history.adding([failure])
        XCTAssertNil(changed.warning)
        let reloaded = await ActivityHistory.load(home: home)
        let row = try XCTUnwrap(reloaded.records.first)
        XCTAssertTrue(row.failed)
        XCTAssertNil(row.restoredID)
        XCTAssertNil(row.failure)
        let file = home.appending(path: "Library/Application Support/DiskCove/Activity.json")
        XCTAssertFalse(try String(contentsOf: file, encoding: .utf8).contains("private diagnostic"))
        let expired = await ActivityHistory.load(home: home, now: .now.addingTimeInterval(31 * 86_400))
        XCTAssertFalse(expired.canClear)
        XCTAssertFalse(fm.fileExists(atPath: file.path))
        XCTAssertEqual(try Data(contentsOf: item.trashed), contents)
    }

    func testOversizedCleanupKeepsCurrentResultsAndSavesOnlyNewest() async throws {
        let (home, _) = try scenario()
        let history = await ActivityHistory.load(home: home)
        let entries = (0...10_000).map { ActivityRecord(.trash, title: "File \($0)") }
        let added = await history.adding(entries)
        XCTAssertEqual(added.records.count, 10_001)
        XCTAssertNotNil(added.warning)
        let saved = await ActivityHistory.load(home: home)
        XCTAssertNil(saved.warning)
        XCTAssertEqual(saved.records.count, 10_000)
        XCTAssertEqual(saved.records.first?.id, entries.last?.id)
        XCTAssertEqual(saved.records.last?.id, entries[1].id)
    }
}
