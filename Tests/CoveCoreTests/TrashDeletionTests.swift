import Darwin
import Foundation
import os
import XCTest
@testable import CoveCore

extension XCTestCase {
    func deletionJournal(_ home: URL, for deletion: TrashDeletion) throws -> CleanupJournal {
        try FileManager.default.createDirectory(at: home.appending(path: "Library/Application Support"),
                                                withIntermediateDirectories: true)
        let file = SupportFile(home: home, filename: UUID().uuidString + ".jsonl")
        return try CleanupJournal(file: file, source: "Trash Review", planned: deletion.count)
    }
}

final class TrashDeletionTests: XCTestCase {
    private let fm = FileManager.default

    @discardableResult
    private func file(_ home: URL, _ path: String, size: Int = 20_000) throws -> URL {
        let url = home.appending(path: path, directoryHint: .notDirectory)
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(repeating: 42, count: size).write(to: url)
        return url
    }

    func testSelectiveDeletionUsesOnlyVisibleRegularFilesAndLeavesFoldersAndOtherFiles() throws {
        let home = try fixture()
        let a = try file(home, ".Trash/Alpha.txt")
        let b = try file(home, ".Trash/Bravo.pdf", size: 128_000)
        let nested = try file(home, ".Trash/Folder/Keep")
        let hidden = try file(home, ".Trash/.system-data")
        let executable = try file(home, ".Trash/script")
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        try fm.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1)], ofItemAtPath: a.path)
        let report = try TrashInventory(home: home, mounts: []).scan()
        let bin = try XCTUnwrap(report.bins.first)
        let eligible = bin.items.filter(\.canDelete)
        XCTAssertEqual(eligible.map(\.id), [b, a])
        XCTAssertEqual(report.deletableBytes, eligible.reduce(0) { $0 + $1.bytes })
        XCTAssertEqual(bin.shown(search: "", order: .date).last?.id, a)
        XCTAssertEqual(bin.shown(search: "", order: .name).filter(\.canDelete).map(\.id), [a, b])
        XCTAssertEqual(bin.shown(search: "", order: .type).filter(\.canDelete).map(\.id), [b, a])
        XCTAssertEqual(bin.shown(search: "BRAVO", order: .size).map(\.id), [b])
        XCTAssertEqual(eligible.first?.previewURL(), b)
        for blocked in [hidden, executable, nested, nested.deletingLastPathComponent(), home] {
            XCTAssertNil(TrashDeletion(report: report, selection: [a, blocked]))
        }
        XCTAssertNil(TrashDeletion(report: report, selection: []))
        let plan = try XCTUnwrap(TrashDeletion(report: report, selection: [b]))
        let records = plan.execute(ignoring: .init(), journal: try deletionJournal(home, for: plan), shouldStop: { false }, progress: { _, _ in })
        XCTAssertEqual(records.map(\.kind), [.permanent])
        XCTAssertEqual(records.map(\.failed), [false])
        XCTAssertFalse(fm.fileExists(atPath: b.path))
        for keep in [a, nested, hidden, executable] { XCTAssertTrue(fm.fileExists(atPath: keep.path)) }
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: bin.id.path).count, 4)
        XCTAssertNil(eligible.first?.previewURL())
    }

    func testChangedItemsNewIgnoreRulesLinksAndReplacedBinCannotDelete() throws {
        let home = try fixture()
        let file = try file(home, ".Trash/Sample.txt")
        let before = try TrashInventory(home: home, mounts: []).scan()
        let item = try XCTUnwrap(before.bins.first?.items.first)
        let plan = try XCTUnwrap(TrashDeletion(report: before, selection: [file]))
        let ignore = IgnoreList(paths: [file.path])
        XCTAssertTrue(plan.conflicts(with: ignore))
        XCTAssertTrue(plan.execute(ignoring: ignore, journal: try deletionJournal(home, for: plan), shouldStop: { false }, progress: { _, _ in })[0].failed)
        XCTAssertTrue(plan.execute(ignoring: .init(), journal: try deletionJournal(home, for: plan), shouldStop: { true }, progress: { _, _ in }).isEmpty)
        XCTAssertTrue(fm.fileExists(atPath: file.path))

        let source = try self.file(home, "Outside")
        let bin = file.deletingLastPathComponent()
        let moved = home.appending(path: "Replaced", directoryHint: .isDirectory)
        try fm.moveItem(at: bin, to: moved)
        try fm.createDirectory(at: bin, withIntermediateDirectories: false)
        try fm.createSymbolicLink(at: file, withDestinationURL: source)
        XCTAssertNil(item.previewURL())
        XCTAssertTrue(plan.execute(ignoring: .init(), journal: try deletionJournal(home, for: plan), shouldStop: { false }, progress: { _, _ in })[0].failed)
        XCTAssertEqual(try fm.destinationOfSymbolicLink(atPath: file.path), source.path)
        XCTAssertTrue(fm.fileExists(atPath: source.path))
        XCTAssertTrue(fm.fileExists(atPath: moved.appending(path: "Sample.txt").path))
        let next = try self.file(home, ".Trash/Next.txt")
        let snapshot = try TrashInventory(home: home, mounts: []).scan()
        let changed = try XCTUnwrap(TrashDeletion(report: snapshot, selection: [next]))
        try Data("replacement".utf8).write(to: next, options: .atomic)
        XCTAssertTrue(changed.execute(ignoring: .init(), journal: try deletionJournal(home, for: changed), shouldStop: { false }, progress: { _, _ in })[0].failed)
        XCTAssertEqual(try Data(contentsOf: next), Data("replacement".utf8))
    }

    func testBulkSelectionAcrossBinsSkipsOpenFilesAndLeavesOtherAccountsAlone() throws {
        let home = try fixture()
        let drive = home.appending(path: "Volume", directoryHint: .isDirectory)
        let local = try file(home, ".Trash/Report.txt")
        let open = try file(home, ".Trash/Working.txt")
        let handle = try FileHandle(forReadingFrom: open)
        defer { try? handle.close() }
        let external = try file(drive, ".Trashes/\(getuid())/Report.txt")
        let unrelated = try file(drive, ".Trashes/\(getuid() + 1)/Other.txt")
        let report = try TrashInventory(home: home, mounts: [drive]).scan()
        XCTAssertNil(TrashDeletion(report: report, selection: [unrelated]))
        let plan = try XCTUnwrap(TrashDeletion(report: report, selection: [local, open, external]))
        XCTAssertEqual(plan.count, 3)
        let results = plan.execute(ignoring: .init(), journal: try deletionJournal(home, for: plan), shouldStop: { false }, progress: { _, _ in })
        XCTAssertEqual(results.filter(\.failed).compactMap(\.detail), [open.path])
        XCTAssertTrue(fm.fileExists(atPath: open.path))
        XCTAssertTrue(fm.fileExists(atPath: unrelated.path))
        XCTAssertFalse(fm.fileExists(atPath: local.path))
        XCTAssertFalse(fm.fileExists(atPath: external.path))
    }

    func testOpenInodeOutputRejectsUnknownTruncatedAndErrorResponses() {
        XCTAssertEqual(parseOpenInodes(Data(), status: 1), [])
        XCTAssertNil(parseOpenInodes(Data(), status: 0))
        let mixed = Data("p43\nf7\ni486\nf11\ni490\np28\nf1\ni486\n".utf8)
        XCTAssertEqual(parseOpenInodes(mixed, status: 1), [486, 490])
        XCTAssertEqual(parseOpenInodes(mixed, status: 0), [486, 490])
        XCTAssertNil(parseOpenInodes(mixed, status: 2))
        for invalid in ["p3\n", "f7\ni486\n", "p3\nf7\ni48", "p3\nf7\n", "lsof: warning\n", "p3\nf7\ni?\n"] {
            XCTAssertNil(parseOpenInodes(Data(invalid.utf8), status: 1))
        }
    }

    func testOpeningFileAfterCheckPreventsRemovalAndStoppingPreservesRemainingItems() throws {
        let home = try fixture()
        let paths = try (0..<3).map { try file(home, ".Trash/\($0).txt") }
        let report = try TrashInventory(home: home, mounts: []).scan()
        let plan = try XCTUnwrap(TrashDeletion(report: report, selection: Set(paths)))
        let second = plan.items[1].id
        let log = OSAllocatedUnfairLock(initialState: [UUID]())
        let reader = OSAllocatedUnfairLock(initialState: FileHandle?.none)
        defer { reader.withLock { try? $0?.close() } }
        let records = plan.execute(ignoring: .init(), journal: try deletionJournal(home, for: plan), shouldStop: { log.withLock { $0.count == 2 } }, record: { record in
            log.withLock { $0.append(record.id) }
            if log.withLock({ $0.count == 1 }) {
                reader.withLock { $0 = try? FileHandle(forReadingFrom: second) }
            }
        }, progress: { _, _ in })
        XCTAssertNotNil(reader.withLock { $0 })
        XCTAssertEqual(log.withLock { $0 }, records.map(\.id))
        XCTAssertEqual(records.map(\.failed), [false, true])
        XCTAssertTrue(fm.fileExists(atPath: second.path))
        XCTAssertTrue(fm.fileExists(atPath: plan.items[2].id.path))
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: second.deletingLastPathComponent().path).count, 2)
    }

    func testBulkTrashPerformanceAndOpenFilePreservation() throws {
        guard #available(macOS 26, *) else { throw XCTSkip("Requires kernel open-file protection") }
        let home = try fixture()
        let count = ProcessInfo.processInfo.environment["DISKCOVE_BENCHMARK"] == "1" ? 1_000 : 200
        let paths = try (0..<count).map { try file(home, ".Trash/Report \($0).txt", size: 512) }
        let unreadable = try XCTUnwrap(paths.last)
        try fm.setAttributes([.posixPermissions: 0o000], ofItemAtPath: unreadable.path)
        let report = try TrashInventory(home: home, mounts: []).scan()
        let plan = try XCTUnwrap(TrashDeletion(report: report, selection: Set(paths)))
        let preserved = plan.items[count / 2].id == unreadable ? plan.items[0] : plan.items[count / 2]
        guard TrashDeletion.bulkVolume(preserved) != nil else { throw XCTSkip("Requires supported APFS") }
        let handle = try FileHandle(forReadingFrom: preserved.id)
        defer { try? handle.close() }
        var expected = Set([preserved.id])
        if !fm.isReadableFile(atPath: unreadable.path) { expected.insert(unreadable) }
        let start = ContinuousClock.now
        let records = plan.execute(ignoring: .init(), journal: try deletionJournal(home, for: plan), shouldStop: { false }, progress: { _, _ in })
        print("DiskCove benchmark trash files=\(count) time=\(start.duration(to: .now))")
        XCTAssertEqual(records.count, count)
        let failures = Set(records.filter(\.failed).compactMap(\.detail))
        XCTAssertTrue(failures == Set(expected.map(\.path)), "Unexpected failures: \(failures.count)")
        XCTAssertTrue(preserved.file?.isCurrent() == true)
        let remaining = try fm.contentsOfDirectory(atPath: preserved.id.deletingLastPathComponent().path)
        XCTAssertTrue(Set(remaining) == Set(expected.map(\.lastPathComponent)), "\(remaining.count) files left")
    }

    func testOriginalIgnoreRuleSurvivesTrashRenameAndInPlaceEditWithoutEnablingRestore() async throws {
        let home = try fixture()
        let original = try file(home, "Downloads/Report.txt")
        let bin = home.appending(path: ".Trash", directoryHint: .isDirectory)
        for dir in [bin, home.appending(path: "Library/Application Support")] {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        let target = bin.appending(path: "Report.txt", directoryHint: .notDirectory)
        let receipt = try XCTUnwrap(TrashRecovery.record(original, bin: bin) { source in
            try fm.moveItem(at: source, to: target)
            return target
        })
        let empty = await ActivityHistory.load(home: home)
        let history = await empty.adding([ActivityRecord(.trash, title: original.lastPathComponent, receipt: receipt)])
        let ignored = IgnoreList(paths: [original.path])
        let inventory = TrashInventory(home: home, mounts: [])
        let renamed = bin.appending(path: "Changed.txt", directoryHint: .notDirectory)
        try fm.moveItem(at: target, to: renamed)
        for edit in [false, true] {
            if edit {
                let writer = try FileHandle(forWritingTo: renamed)
                try writer.truncate(atOffset: 1024)
                try writer.close()
            }
            let report = try inventory.scan(history: history)
            XCTAssertNil(report.bins.first?.items.first?.receipt)
            XCTAssertFalse(try XCTUnwrap(report.bins.first?.items.first).canRestore)
            XCTAssertTrue(try inventory.scan(ignoring: ignored, history: history).bins[0].items.isEmpty)
            let plan = try XCTUnwrap(TrashDeletion(report: report, selection: [renamed]))
            XCTAssertTrue(plan.conflicts(with: ignored))
            XCTAssertTrue(plan.execute(ignoring: ignored, journal: try deletionJournal(home, for: plan), shouldStop: { false }, progress: { _, _ in })[0].failed)
            XCTAssertTrue(fm.fileExists(atPath: renamed.path))
        }
        try fm.moveItem(at: renamed, to: target)
        try Data("saved atomically".utf8).write(to: target, options: .atomic)
        XCTAssertTrue(try inventory.scan(ignoring: ignored, history: history).bins[0].items.isEmpty)
        XCTAssertNil(try inventory.scan(history: history).bins[0].items.first?.receipt)
    }

    func testReceiptMatchRequiresCurrentFileAndRespectsIgnoredOriginal() async throws {
        let home = try fixture()
        let original = try file(home, "Downloads/Report.txt")
        let bin = home.appending(path: ".Trash", directoryHint: .isDirectory)
        for dir in [bin, home.appending(path: "Library/Application Support")] {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        let target = bin.appending(path: "Report 2.txt", directoryHint: .notDirectory)
        let receipt = try XCTUnwrap(TrashRecovery.record(original, bin: bin) { source in
            try fm.moveItem(at: source, to: target)
            return target
        })
        let empty = await ActivityHistory.load(home: home)
        let history = await empty.adding([ActivityRecord(.trash, title: original.lastPathComponent, receipt: receipt)])
        let inventory = TrashInventory(home: home, mounts: [])
        let report = try inventory.scan(history: history)
        let matched = try XCTUnwrap(report.bins.first?.items.first)
        XCTAssertEqual(matched.receipt?.id, receipt.id)
        XCTAssertTrue(matched.canRestore)
        let ignored = IgnoreList(paths: [original.path])
        XCTAssertTrue(try inventory.scan(ignoring: ignored, history: history).bins[0].items.isEmpty)
        XCTAssertTrue(try XCTUnwrap(TrashDeletion(report: report, selection: [target])).conflicts(with: ignored))
        try XCTUnwrap(matched.receipt).restore()
        XCTAssertTrue(fm.fileExists(atPath: original.path))
        try file(home, ".Trash/Report 2.txt")
        let replacement = try XCTUnwrap(inventory.scan(history: history).bins.first?.items.first)
        XCTAssertNil(replacement.receipt)
        XCTAssertFalse(replacement.canRestore)
    }
}
