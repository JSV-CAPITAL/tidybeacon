import Foundation
import XCTest
@testable import CoveCore

final class RecoveryReviewTests: XCTestCase {
    private func move(_ name: String, in home: URL) throws -> TrashRecovery {
        let bin = home.appending(path: ".Trash", directoryHint: .isDirectory)
        let source = home.appending(path: "Downloads/\(name)")
        for directory in [bin, source.deletingLastPathComponent(), home.appending(path: "Library/Application Support")] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        try Data(name.utf8).write(to: source)
        return try XCTUnwrap(TrashRecovery.record(source, bin: bin) {
            let destination = bin.appending(path: UUID().uuidString)
            try FileManager.default.moveItem(at: $0, to: destination)
            return destination
        })
    }

    private func entry(_ file: TrashRecovery) -> ActivityRecord {
        ActivityRecord(.trash, title: file.original.lastPathComponent, receipt: file)
    }

    func testSessionReviewAfterRelaunchKeepsReasonsAndOmitsRestoredAndFailedMoves() async throws {
        let home = try fixture()
        let older = try move("Older", in: home)
        let occupied = try move("Occupied", in: home)
        let restored = try move("Restored", in: home)
        let ready = try move("Ready", in: home)
        var history = await ActivityHistory.load(home: home)
        history = await history.adding([entry(older)])
        let latest = entry(ready)
        history = await history.adding([latest, entry(restored), entry(occupied),
                                        .init(.trash, title: "Unverified"), .init(.trash, title: "Failed", failure: "error")])
        try Data("Keep".utf8).write(to: occupied.original)
        history = await history.adding(TrashRecovery.restore([restored], ignoring: .init()))
        XCTAssertNil(history.warning)
        let loaded = await ActivityHistory.load(home: home)
        let ignored = IgnoreList(paths: [older.original.path])
        let all = try RecoverySession.review(loaded, cleanupID: nil, ignoring: ignored)
        XCTAssertEqual(all.count, 2)
        let first = try XCTUnwrap(all.first)
        XCTAssertEqual(first.id, latest.id)
        XCTAssertEqual(first.items.map(\.record.title), ["Unverified", "Occupied", "Ready"])
        XCTAssertEqual(first.items.compactMap(\.unavailable).count, 2)
        XCTAssertEqual(first.items.compactMap(\.ready?.id), [ready.id])
        XCTAssertNotNil(all.last?.items.first?.unavailable)
        let one = try RecoverySession.review(loaded, cleanupID: latest.id, ignoring: ignored)
        XCTAssertEqual(one.map(\.id), [latest.id])
        XCTAssertEqual(try Data(contentsOf: occupied.original), Data("Keep".utf8))
        XCTAssertFalse(FileManager.default.fileExists(atPath: ready.original.path))
    }

    func testRetryPutBackUsesUnresolvedReceiptsAndSkipsOccupiedDestinations() async throws {
        let home = try fixture()
        let files = try ["Ready", "Occupied", "Resolved"].map { try move($0, in: home) }
        var history = await ActivityHistory.load(home: home)
        history = await history.adding(files.map(entry))
        let results = FileUseChecks.$current.withValue(FileUseChecks(shouldStop: { true })) {
            TrashRecovery.restore(files, ignoring: .init())
        }
        XCTAssertEqual(results.compactMap(\.fileUseFailure), [.cancelled, .cancelled, .cancelled])
        history = await history.adding(results, retries: CleanupRetry.restore(files, results: results))
        history = await ActivityHistory.load(home: home)
        let retry = try XCTUnwrap(history.cleanupRetries.first)
        XCTAssertEqual(retry.count, 3)
        try Data("Keep".utf8).write(to: files[1].original)
        history = await history.adding([.init(.restore, title: "Resolved", receipt: files[2])])
        XCTAssertEqual(history.cleanupRetries.first?.count, 2)
        let result = try retry.review(ignoring: .init(), history: history,
                                      applications: Applications(home: home, applications: home.appending(path: "Apps")),
                                      isRunning: { _ in false }, isKnown: { _ in false })
        guard case .restore(let eligible) = result else { return XCTFail("Expected a Put Back review") }
        XCTAssertEqual(eligible.map(\.id), [files[0].id])
        XCTAssertEqual(try Data(contentsOf: files[1].original), Data("Keep".utf8))
        XCTAssertTrue(files.allSatisfy { FileManager.default.fileExists(atPath: $0.trashed.path) })
    }

    func testVersionsWithDifferentTrashNamesShareOneDestination() throws {
        let home = try fixture()
        let first = try move("Notes.txt", in: home)
        let second = try move("notes.txt", in: home)
        XCTAssertNotEqual(first.trashed, second.trashed)
        XCTAssertEqual(first.destinationKey, second.destinationKey)
    }
}
