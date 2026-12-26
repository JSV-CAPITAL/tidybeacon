import XCTest
import Foundation
@testable import CoveCore

final class BatchRecoveryTests: XCTestCase {
    private let fm = FileManager.default

    private func move(_ name: String, in home: URL, as alias: String? = nil) throws -> TrashRecovery {
        let bin = home.appending(path: ".Trash", directoryHint: .isDirectory)
        let source = home.appending(path: "Downloads/\(name)")
        for dir in [bin, source.deletingLastPathComponent(), home.appending(path: "Library/Application Support")] {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        try Data(name.utf8).write(to: source)
        return try XCTUnwrap(TrashRecovery.record(source, bin: bin) { original in
            let destination = bin.appending(path: alias ?? name)
            try self.fm.moveItem(at: original, to: destination)
            return destination
        })
    }

    private func entry(_ file: TrashRecovery) -> ActivityRecord {
        ActivityRecord(.trash, title: file.original.lastPathComponent, receipt: file)
    }

    func testCleanupGroupsSurviveRelaunchAndRestoreOnlySelectedFiles() async throws {
        let home = try fixture()
        let older = try move("Older.txt", in: home)
        let first = try move("First.txt", in: home)
        let second = try move("Second.txt", in: home, as: "Second 2.txt")
        var history = await ActivityHistory.load(home: home)
        history = await history.adding([entry(older)])
        history = await history.adding([entry(first), .init(.trash, title: "Folder"), entry(second)])
        history = await ActivityHistory.load(home: home)
        let id = try XCTUnwrap(history.records.first?.cleanupID)
        let batch = try history.recoverable(cleanupID: id, ignoring: .init()).compactMap(\.recovery)
        XCTAssertEqual(batch.map(\.id), [second.id, first.id])
        let results = TrashRecovery.restore(batch, ignoring: .init())
        XCTAssertEqual(results.compactMap(\.restoredID), [second.id, first.id])
        XCTAssertEqual(CleanupOutcome(results)?.completed, 2)
        let saved = await history.adding(results)
        XCTAssertNil(saved.warning)
        let after = await ActivityHistory.load(home: home)
        let remaining = try after.recoverable(cleanupID: nil, ignoring: .init())
        XCTAssertEqual(remaining.compactMap(\.recovery?.id), [older.id])
        XCTAssertTrue(fm.fileExists(atPath: older.trashed.path))
        XCTAssertEqual(try Data(contentsOf: second.original), Data("Second.txt".utf8))
    }

    func testChangedIgnoredAndOccupiedFilesDoNotPreventOtherRestores() async throws {
        let home = try fixture()
        let files = try ["Occupied", "Original ignored", "Trash ignored", "Changed", "Ready"].map { try move($0, in: home) }
        let initial = await ActivityHistory.load(home: home)
        let history = await initial.adding(files.map(entry))
        let ignored = IgnoreList(paths: [files[1].original.path, files[2].trashed.path])
        let shown = try history.recoverable(cleanupID: nil, ignoring: ignored)
        XCTAssertEqual(shown.compactMap(\.recovery?.id), [files[4].id, files[3].id, files[0].id])
        let replacement = Data("Keep me".utf8)
        try replacement.write(to: files[0].original)
        try replacement.write(to: files[3].trashed, options: .atomic)
        let results = TrashRecovery.restore(files, ignoring: ignored)
        XCTAssertEqual(results.map(\.failed), [true, true, true, true, false])
        XCTAssertEqual(results.compactMap(\.restoredID), [files[4].id])
        XCTAssertEqual(CleanupOutcome(results)?.failed, 4)
        XCTAssertEqual(try Data(contentsOf: files[0].original), replacement)
        XCTAssertEqual(try Data(contentsOf: files[3].trashed), replacement)
        for item in files.prefix(4) { XCTAssertTrue(fm.fileExists(atPath: item.trashed.path)) }
    }

    func testOlderHistoryRemainsRecoverableWithoutGrouping() async throws {
        let home = try fixture()
        let file = try move("Before update", in: home)
        let initial = await ActivityHistory.load(home: home)
        let history = await initial.adding([entry(file)])
        XCTAssertNil(history.warning)
        let archive = home.appending(path: "Library/Application Support/DiskCove/Activity.json")
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: archive)) as? [String: Any])
        var rows = try XCTUnwrap(json["records"] as? [[String: Any]])
        rows[0].removeValue(forKey: "cleanupID")
        json["records"] = rows
        try JSONSerialization.data(withJSONObject: json).write(to: archive, options: .atomic)
        let loaded = await ActivityHistory.load(home: home)
        XCTAssertNil(loaded.warning)
        let recovered = try loaded.recoverable(cleanupID: nil, ignoring: .init())
        XCTAssertEqual(recovered.first?.recovery?.id, file.id)
        XCTAssertNil(recovered.first?.cleanupID)
    }
}
