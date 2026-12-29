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

    func testFolderReviewBeyondLargestIndexAndBoundedSelections() async throws {
        let home = try fixture()
        let root = home.appending(path: "Documents", directoryHint: .isDirectory)
        let scanner = CoveCore.Scanner(home: home)
        for i in 0..<SpaceInventory.largestLimit { try write(root, "File-\(i).txt") }
        let photo = try write(root, "Album/Older.jpg")
        try fm.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1)], ofItemAtPath: photo.path)
        let inventory = try scanner.explore(root)
        let index = await inventory.entries(in: root, largest: true)
        XCTAssertEqual(index.count, SpaceInventory.largestLimit)
        let review = try inventory.reviewFolder(root)
        XCTAssertFalse(review.limited)
        XCTAssertEqual(review.report.files.count, 1_001)
        XCTAssertEqual(review.bytes, review.report.files.reduce(0) { $0 + $1.allocated })
        var query = FileQuery()
        query.filter = .old
        query.search = "album"
        let groups = await query.grouped(in: review.report)
        XCTAssertEqual(groups[.images]?.files.map(\.url), [photo])
        let tiny = try inventory.reviewFolder(root, limit: 5)
        XCTAssertTrue(tiny.limited)
        XCTAssertEqual(tiny.report.examined, 5)
        let missing = try XCTUnwrap(Set(review.report.files.map(\.url)).subtracting(index.map(\.id)).first)
        var prior = ExplorerSelection()
        XCTAssertTrue(prior.select(try XCTUnwrap(index.first), in: inventory))
        let picks = try await review.adding([missing], to: prior, using: scanner)
        XCTAssertEqual(prior.count, 1)
        XCTAssertEqual(picks.count, 2)
        XCTAssertTrue(picks.contains(missing))
        XCTAssertNil(TrashPlan(report: review.report, selection: [missing]))
        XCTAssertEqual(try picks.plan(using: scanner).files.count, 2)
    }

    func testFolderReviewCoverageAndProtectedAncestors() async throws {
        let disk = try fixture()
        let home = disk.appending(path: "Home", directoryHint: .isDirectory)
        let root = home.appending(path: "Downloads", directoryHint: .isDirectory)
        var scanner = CoveCore.Scanner(home: home)
        let keep = try write(root, "Choices/Eligible.pdf")
        let ignored = try write(root, "Ignored.txt")
        scanner.ignored.insert(ignored)
        let external = try write(disk, "Elsewhere/Other.txt").deletingLastPathComponent()
        for path in ["Installer.dmg", "Archive.zip", "credentials.txt", "Keys.key", ".hidden/Note.txt",
                     "App.app/Note.txt", "Repo/.git/config", "Repo/Notes.txt", "Vault.encrypted/Secret.txt",
                     "Developer/Project/Notes.txt", "OneDrive/Note.txt", "CloudStorage/Files/Note.txt",
                     "Managed/.harness-run.json", "Managed/Item.jpg", "Lab.utm/Contents/Notes.txt"] {
            try write(root, path)
        }
        let target = try write(root, "Hardlink.txt")
        try fm.linkItem(at: target, to: root.appending(path: "Twin.txt"))
        try fm.createSymbolicLink(at: root.appending(path: "Alias.pdf"), withDestinationURL: keep)
        let locked = try write(root, "Locked/Note.txt").deletingLastPathComponent()
        let inventory = try scanner.explore(root)
        let externalInventory = try scanner.explore(external)
        XCTAssertThrowsError(try externalInventory.reviewFolder(external))
        XCTAssertThrowsError(try inventory.reviewFolder(root.appending(path: "Managed")))
        XCTAssertThrowsError(try inventory.reviewFolder(root.appending(path: "Developer/Project")))
        let full = try scanner.explore(home)
        XCTAssertThrowsError(try full.reviewFolder(home))
        let volume = try SpaceInventory(root, home: home, rules: .init(), volumeRoot: root) { _, _ in }
        XCTAssertThrowsError(try volume.reviewFolder(root))
        try fm.setAttributes([.posixPermissions: 0], ofItemAtPath: locked.path)
        defer { try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: locked.path) }
        let review = try inventory.reviewFolder(root)
        XCTAssertEqual(review.report.files.map(\.url), [keep])
        XCTAssertEqual(review.report.ignored, 1)
        XCTAssertGreaterThanOrEqual(review.report.excluded, 12)
        XCTAssertEqual(review.report.skipped, 1)
        XCTAssertEqual(review.report.accessDenied, 1)
        XCTAssertTrue(review.report.issues.first?.contains("Locked") == true)
        do {
            _ = try await review.adding([keep, target], to: .init(), using: scanner)
            XCTFail("A protected file must invalidate the entire addition")
        } catch SpaceInventory.Failure.selection {}
    }

    private func retry(_ group: CleanupRetry, home: URL, ignoring rules: IgnoreList = .init()) throws -> TrashPlan? {
        let result = try group.review(ignoring: rules, history: nil,
                                      applications: Applications(home: home, applications: home.appending(path: "Apps")),
                                      isRunning: { _ in false }, isKnown: { _ in false })
        guard case .trash(let plan, _) = result else { return nil }
        return plan
    }

    func testExplorerPauseAndRestartRechecksOnlyUntouchedOriginalFiles() async throws {
        let home = try fixture()
        let root = home.appending(path: "Documents", directoryHint: .isDirectory)
        let scanner = CoveCore.Scanner(home: home)
        try fm.createDirectory(at: home.appending(path: "Library/Application Support"), withIntermediateDirectories: true)
        let urls = try Set((0..<105).map { try write(root, "File-\($0).pdf") })
        let review = try scanner.explore(root).reviewFolder(root)
        let picks = try await review.adding(urls, to: .init(), using: scanner)
        let plan = try picks.plan(using: scanner)
        XCTAssertTrue(plan.supportsResume)
        let bulk = try BulkCleanup(groups: CleanupRetry.trash(plan, results: nil), planned: plan.files.count)
        XCTAssertEqual(bulk.groups.first?.pages.map(\.count), [100, 5])
        var history = await ActivityHistory.load(home: home)
        let log = try history.startBatch(source: "Space Explorer", planned: 105, bulk: bulk)
        let finished = plan.files[0].url
        let record = ActivityRecord(.trash, title: "Already moved", detail: finished.path)
        log.record(record)
        _ = await history.adding([record], completing: log)
        history = await ActivityHistory.load(home: home)
        let saved = try XCTUnwrap(history.remaining.first?.groups.first)
        XCTAssertEqual(saved.pages.map(\.count), [100, 4])
        XCTAssertFalse(saved.canRescanPaths)
        let first = try XCTUnwrap(saved.pages.first)
        let changed = first.items[0].url
        let ignored = first.items[1].url
        try Data("different".utf8).write(to: changed, options: .atomic)
        var rules = IgnoreList()
        rules.insert(ignored)
        let resumed = try XCTUnwrap(retry(first, home: home, ignoring: rules))
        XCTAssertTrue(resumed.supportsResume)
        XCTAssertEqual(resumed.files.count, 98)
        XCTAssertTrue(Set(resumed.files.map(\.url)).isDisjoint(with: [finished, changed, ignored]))
        XCTAssertThrowsError(try picks.plan(using: scanner))
        try write(root, ".git")
        XCTAssertNil(try retry(first, home: home))
        XCTAssertTrue(resumed.execute { _ in XCTFail("Protected folder") }.allSatisfy { $0.failure != nil })
    }

    func testExplorerRootReplacementInvalidatesSelectionEvenIfParentAndFilesMoveTogether() async throws {
        let home = try fixture()
        let scanner = CoveCore.Scanner(home: home)
        let root = home.appending(path: "Downloads", directoryHint: .isDirectory)
        let file = try write(root, "Album/Photo.png")
        let review = try scanner.explore(root).reviewFolder(root)
        let picks = try await review.adding([file], to: .init(), using: scanner)
        let plan = try picks.plan(using: scanner)
        let saved = try XCTUnwrap(CleanupRetry.trash(plan, results: nil).first)
        let old = home.appending(path: "Previous", directoryHint: .isDirectory)
        try fm.moveItem(at: root, to: old)
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        try fm.moveItem(at: old.appending(path: "Album"), to: root.appending(path: "Album"))
        XCTAssertTrue(plan.files[0].isCurrent())
        XCTAssertThrowsError(try picks.plan(using: scanner))
        XCTAssertNil(try retry(saved, home: home))
        XCTAssertNotNil(plan.execute { _ in XCTFail("Replaced root") }.first?.failure)
        do {
            _ = try await review.adding([file], to: .init(), using: scanner)
            XCTFail("A changed root cannot be adopted by an old review")
        } catch SpaceInventory.Failure.selection {}
    }
}
