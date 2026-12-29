import Darwin
import Foundation
import XCTest
@testable import CoveCore

final class TrashInterruptionTests: XCTestCase {
    private let fm = FileManager.default
    private let content = Data("disposable fixture".utf8)

    /// Simulate a process exit at an exact journal boundary. All paths are under a new fake home.
    private func interrupted(staged: Bool = true) async throws -> (home: URL, item: TrashStage) {
        let home = try fixture()
        for path in ["Library/Application Support", ".Trash"] {
            try fm.createDirectory(at: home.appending(path: path), withIntermediateDirectories: true)
        }
        let original = home.appending(path: ".Trash/Held.txt", directoryHint: .notDirectory)
        let next = home.appending(path: ".Trash/Untouched.txt", directoryHint: .notDirectory)
        try content.write(to: original)
        try content.write(to: next)
        let history = await ActivityHistory.load(home: home)
        let journal = try history.startBatch(source: "Trash Review", planned: 2)
        try journal.prepareDeletion(at: 0)
        let report = try TrashInventory(home: home, mounts: []).scan()
        let item = try XCTUnwrap(report.bins.first?.items.first { $0.id == original })
        let token = UUID()
        let folder = original.deletingLastPathComponent().appending(component: TrashStage.folder(token), directoryHint: .isDirectory)
        try fm.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let receipt = TrashStage(item: item, before: try XCTUnwrap(metadata(original)), token: token,
                                 staging: try XCTUnwrap(directoryInfo(folder)))
        try journal.prepareDeletion(receipt, at: 0)
        let log = home.appending(path: "Library/Application Support/DiskCove/Cleanup.jsonl")
        XCTAssertEqual(try XCTUnwrap(metadata(log)).st_mode & 0o777, 0o600)
        let checkpoint = try XCTUnwrap(CleanupJournal.decode(Data(contentsOf: log)).0.deletion)
        XCTAssertEqual(checkpoint.stage?.file, receipt.file)
        XCTAssertEqual(checkpoint.stage?.staged, receipt.staged)
        XCTAssertEqual(checkpoint.stage?.staging, receipt.staging)
        XCTAssertTrue(receipt.folder.lastPathComponent.hasPrefix("TidyBeacon Review "))
        if staged { try fm.moveItem(at: original, to: receipt.staged) }
        return (home, receipt)
    }

    func testStoppingBetweenFilesPreservesExactlyOneCompletedResult() async throws {
        let home = try fixture()
        for path in ["Library/Application Support", ".Trash"] {
            try fm.createDirectory(at: home.appending(path: path), withIntermediateDirectories: true)
        }
        let files = ["One", "Two"].map { home.appending(path: ".Trash/\($0).txt", directoryHint: .notDirectory) }
        for file in files { try content.write(to: file) }
        let history = await ActivityHistory.load(home: home)
        let journal = try history.startBatch(source: "Trash Review", planned: files.count)
        let report = try TrashInventory(home: home, mounts: []).scan()
        let plan = try XCTUnwrap(TrashDeletion(report: report, selection: Set(files)))
        let results = plan.execute(ignoring: .init(), journal: journal, shouldStop: { journal.count > 0 },
                                   progress: { _, _ in })
        XCTAssertEqual(results.map(\.failed), [false])
        // Skip ActivityHistory.adding to simulate an exit after the result reached disk.
        for _ in 0..<2 {
            let reopened = await ActivityHistory.load(home: home)
            let review = try XCTUnwrap(reopened.trashInterruptions.first)
            XCTAssertEqual(reopened.records.map(\.id), results.map(\.id))
            XCTAssertEqual(review.untouched, 1)
            XCTAssertEqual(review.completed, 1)
            XCTAssertEqual(files.filter { fm.fileExists(atPath: $0.path) }.count, 1)
        }
    }

    func testBeforeRenameLeavesBothItemsUntouchedAndDoesNotResume() async throws {
        let (home, item) = try await interrupted(staged: false)
        for _ in 0..<2 {
            let history = await ActivityHistory.load(home: home)
            let review = try XCTUnwrap(history.trashInterruptions.first)
            XCTAssertEqual(review.untouched, 2)
            XCTAssertEqual(review.completed, 0)
            XCTAssertEqual(review.state, .untouched)
            XCTAssertTrue(history.remaining.isEmpty)
            XCTAssertEqual(try Data(contentsOf: item.original), content)
        }
    }

    func testStagedFileRemainsUntilApprovedAndCannotBeReturnedTwice() async throws {
        let (home, item) = try await interrupted()
        let initial = await ActivityHistory.load(home: home)
        XCTAssertEqual(initial.trashInterruptions.first?.state, .stranded)
        let history = await ActivityHistory.load(home: home)
        let review = try XCTUnwrap(history.trashInterruptions.first)
        XCTAssertEqual(review.untouched, 1)
        XCTAssertEqual(review.state, .stranded)
        XCTAssertFalse(fm.fileExists(atPath: item.original.path))
        XCTAssertEqual(try Data(contentsOf: item.staged), content)
        let returned = try await history.returningToTrash(review, ignoring: .init())
        XCTAssertEqual(returned.trashInterruptions.first?.state, .returned)
        XCTAssertEqual(try Data(contentsOf: item.original), content)
        XCTAssertFalse(fm.fileExists(atPath: item.folder.path))
        let reopened = await ActivityHistory.load(home: home)
        XCTAssertEqual(reopened.trashInterruptions.first?.state, .returned)
        do {
            _ = try await history.returningToTrash(review, ignoring: .init())
            XCTFail("Stale review accepted")
        } catch {}
        XCTAssertTrue(reopened.records.isEmpty)
    }

    func testMissingStagedFileCannotBeCountedAsDeleted() async throws {
        let (home, item) = try await interrupted()
        let elsewhere = home.appending(path: "Elsewhere.txt")
        try fm.moveItem(at: item.staged, to: elsewhere)
        let history = await ActivityHistory.load(home: home)
        let review = try XCTUnwrap(history.trashInterruptions.first)
        XCTAssertEqual(review.state, .uncertain)
        XCTAssertEqual(review.completed, 0)
        XCTAssertEqual(review.untouched, 1)
        XCTAssertEqual(try Data(contentsOf: elsewhere), content)
        XCTAssertTrue(history.records.isEmpty)
    }

    func testFreshCheckRejectsNewExclusionAndNameCollisionWithoutOverwrite() async throws {
        let (home, item) = try await interrupted()
        let history = await ActivityHistory.load(home: home)
        let review = try XCTUnwrap(history.trashInterruptions.first)
        let ignored = IgnoreList(paths: [item.original.path])
        do {
            _ = try await history.returningToTrash(review, ignoring: ignored)
            XCTFail("Ignored file accepted")
        } catch {}
        let other = Data("new file".utf8)
        try other.write(to: item.original)
        do {
            _ = try await history.returningToTrash(review, ignoring: .init())
            XCTFail("Destination collision accepted")
        } catch {}
        let updated = await history.recheckingTrash(ignoring: .init())
        XCTAssertEqual(updated.trashInterruptions.first?.state, .uncertain)
        XCTAssertEqual(try Data(contentsOf: item.original), other)
        XCTAssertEqual(try Data(contentsOf: item.staged), content)
    }

    func testChangedOrSharedStageAndSymlinkSubstitutionRemainUncertain() async throws {
        let (home, item) = try await interrupted()
        let history = await ActivityHistory.load(home: home)
        let review = try XCTUnwrap(history.trashInterruptions.first)
        let extra = item.folder.appending(path: "Extra.txt")
        try content.write(to: extra)
        let shared = await history.recheckingTrash(ignoring: .init())
        XCTAssertEqual(shared.trashInterruptions.first?.state, .uncertain)
        try fm.moveItem(at: extra, to: home.appending(path: "Outside.txt"))
        try content.write(to: item.staged, options: .atomic)
        let changed = await history.recheckingTrash(ignoring: .init())
        XCTAssertEqual(changed.trashInterruptions.first?.state, .uncertain)
        let elsewhere = home.appending(path: "Relocated", directoryHint: .isDirectory)
        try fm.moveItem(at: item.folder, to: elsewhere)
        try fm.createSymbolicLink(at: item.folder, withDestinationURL: elsewhere)
        do {
            _ = try await history.returningToTrash(review, ignoring: .init())
            XCTFail("Redirected staging folder accepted")
        } catch {}
        XCTAssertEqual(try Data(contentsOf: elsewhere.appending(path: "Held.txt")), content)
        XCTAssertFalse(fm.fileExists(atPath: item.original.path))
    }

    func testNamesWithoutReceiptsNeverAuthorizeMovesAndChangedJournalStopsDeletion() async throws {
        let home = try fixture()
        for path in ["Library/Application Support", ".Trash/DiskCove Review \(UUID())", ".Trash/\(TrashStage.folder(UUID()))"] {
            try fm.createDirectory(at: home.appending(path: path), withIntermediateDirectories: true)
        }
        let original = home.appending(path: ".Trash/No-receipt.txt", directoryHint: .notDirectory)
        try content.write(to: original)
        let history = await ActivityHistory.load(home: home)
        XCTAssertTrue(history.trashInterruptions.isEmpty)
        let journal = try history.startBatch(source: "Trash Review", planned: 1)
        let report = try TrashInventory(home: home, mounts: []).scan()
        let plan = try XCTUnwrap(TrashDeletion(report: report, selection: [original]))
        let log = home.appending(path: "Library/Application Support/DiskCove/Cleanup.jsonl")
        try content.write(to: log, options: .atomic)
        XCTAssertTrue(plan.execute(ignoring: .init(), journal: journal, shouldStop: { false }, progress: { _, _ in }).isEmpty)
        XCTAssertTrue(journal.failed)
        XCTAssertEqual(try Data(contentsOf: original), content)
    }
}
