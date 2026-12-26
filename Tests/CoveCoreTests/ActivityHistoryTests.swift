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
