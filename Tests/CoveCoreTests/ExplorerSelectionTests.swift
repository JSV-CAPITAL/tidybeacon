import XCTest
@testable import CoveCore

final class ExplorerSelectionTests: XCTestCase {
    private let fm = FileManager.default

    @discardableResult
    private func write(_ home: URL, _ name: String) throws -> URL {
        let file = home.appending(path: name, directoryHint: .notDirectory)
        try fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(repeating: 17, count: 8192).write(to: file)
        return file
    }

    func testIndividualPicksAcrossFoldersKeepExactTotalAndRecovery() async throws {
        let home = try fixture()
        let scanner = CoveCore.Scanner(home: home)
        let note = try write(home, "Documents/Note.txt")
        let zip = try write(home, "Downloads/Archive.zip")
        let untouched = try write(home, "Documents/Leave me.pdf")
        let inventory = try scanner.explore(home)
        let files = await inventory.entries(in: home, largest: true)
        let text = try XCTUnwrap(files.first { $0.id == note })
        let archive = try XCTUnwrap(files.first { $0.id == zip })
        XCTAssertEqual(text.previewURL(), note)
        XCTAssertFalse(archive.canPreview)
        var picks = ExplorerSelection()
        XCTAssertThrowsError(try picks.plan(using: scanner))
        XCTAssertTrue(picks.select(text, in: inventory))
        XCTAssertFalse(picks.select(text, in: inventory))
        XCTAssertTrue(picks.select(archive, in: inventory))
        XCTAssertEqual(picks.count, 2)
        XCTAssertEqual(picks.bytes, text.allocated + archive.allocated)
        picks.remove(note)
        XCTAssertEqual(picks.bytes, archive.allocated)
        XCTAssertTrue(picks.select(text, in: inventory))
        let plan = try picks.plan(using: scanner)
        XCTAssertEqual(plan.bytes, picks.bytes)
        XCTAssertEqual(plan.files.map(\.url), [note, zip])
        let bin = home.appending(path: ".Trash", directoryHint: .isDirectory)
        try fm.createDirectory(at: bin, withIntermediateDirectories: false)
        let receipts = plan.process(ignoring: .init(), progress: { _ in }) { file in
            try TrashRecovery.record(file, bin: bin) { source in
                let target = bin.appending(component: source.lastPathComponent)
                try self.fm.moveItem(at: source, to: target)
                return target
            }
        }
        XCTAssertEqual(receipts.count, 2)
        XCTAssertTrue(fm.fileExists(atPath: untouched.path))
        for receipt in receipts {
            XCTAssertNil(receipt.failure)
            let recovery = try XCTUnwrap(receipt.recovery)
            try recovery.restore()
            XCTAssertEqual(try Data(contentsOf: recovery.original), Data(repeating: 17, count: 8192))
        }
    }

    func testProtectedAndExternalLocationsStayReadOnly() async throws {
        let disk = try fixture()
        let home = disk.appending(path: "Home", directoryHint: .isDirectory)
        let scanner = CoveCore.Scanner(home: home)
        try write(disk, "Other/External.txt")
        for path in ["Library/Report.pdf", "Applications/Test.app/Contents/Doc.txt", "Documents/Project/Code.txt",
                     "Downloads/Incomplete.download/Note.txt", "Downloads/Owned.pdf", "Downloads/Ready.zip",
                     "Downloads/Ready.zip.aria2", "Dropbox/Note.pdf", "OneDrive-Files/Note.pdf",
                     "Library/CloudStorage/SomeProvider/Note.pdf", "Documents/.secret/Note.txt",
                     "Documents/credentials.txt", "Documents/Script.sh", "Documents/Database.sqlite"] {
            try write(home, path)
        }
        try write(home, "Documents/Project/.git/config")
        let script = try write(home, "Downloads/Executable.txt")
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        let volume = try SpaceInventory(home, home: home, rules: .init(), volumeRoot: home) { _, _ in }
        var picks = ExplorerSelection()
        for entry in await volume.entries(in: home, largest: true) {
            XCTAssertFalse(picks.select(entry, in: volume))
        }
        let inventory = try scanner.explore(disk)
        for entry in await inventory.entries(in: disk, largest: true) {
            let selected = picks.select(entry, in: inventory)
            XCTAssertEqual(selected, entry.id.lastPathComponent == "Owned.pdf", entry.id.path)
        }
        XCTAssertEqual(picks.count, 1)
    }

    func testRevalidateBeforeSelectionConfirmationAndEachMove() async throws {
        let home = try fixture()
        var scanner = CoveCore.Scanner(home: home)
        let file = try write(home, "Downloads/Report.txt")
        let inventory = try scanner.explore(home)
        let entries = await inventory.entries(in: home, largest: true)
        let entry = try XCTUnwrap(entries.first)
        var picks = ExplorerSelection()
        XCTAssertTrue(picks.select(entry, in: inventory))
        let plan = try picks.plan(using: scanner)
        scanner.ignored.insert(file)
        XCTAssertThrowsError(try picks.plan(using: scanner))
        let refuse: (URL) -> Void = { _ in XCTFail("An invalidated selection cannot move") }
        XCTAssertNotNil(plan.execute(ignoring: scanner.ignored, move: refuse).first?.failure)
        scanner.ignored = IgnoreList()
        let marker = try write(home, "Downloads/.git")
        XCTAssertThrowsError(try picks.plan(using: scanner))
        XCTAssertNotNil(plan.execute(move: refuse).first?.failure)
        try fm.removeItem(at: marker)
        try Data(repeating: 41, count: 8192).write(to: file, options: .atomic)
        XCTAssertNil(entry.previewURL())
        XCTAssertThrowsError(try picks.plan(using: scanner))
        XCTAssertNotNil(plan.execute(move: refuse).first?.failure)
        picks.remove(file)
        XCTAssertFalse(picks.select(entry, in: inventory))
    }

    func testGrowthFolderReviewUsesFreshDetailsEvenFromSummary() async throws {
        let home = try fixture()
        let scanner = CoveCore.Scanner(home: home)
        let root = home.appending(path: "Documents", directoryHint: .isDirectory)
        try fm.createDirectory(at: home.appending(path: "Library/Application Support"), withIntermediateDirectories: true)
        try write(root, "Album/First.jpg")
        let before = StorageComparison(inventory: try scanner.explore(root))
        try await before.save(before.review())
        let added = try write(root, "Album/Extra.jpg")
        let summary = try SpaceInventory(root, home: home, rules: .init(), detailBudget: 0) { _, _ in }
        XCTAssertTrue(summary.summarized)
        let changes = try await StorageComparison(inventory: summary).review()
        let folder = try XCTUnwrap(changes.changes.first?.current)
        let allowed = await summary.canReviewFolder(folder.id)
        XCTAssertTrue(allowed)
        var picks = ExplorerSelection()
        XCTAssertFalse(picks.select(folder, in: summary))
        let detail = try scanner.explore(folder.id)
        let rows = await detail.entries(in: detail.root, largest: true)
        XCTAssertTrue(picks.select(try XCTUnwrap(rows.first { $0.id == added }), in: detail))
        XCTAssertEqual(try picks.plan(using: scanner).files.map(\.url), [added])
    }
}
