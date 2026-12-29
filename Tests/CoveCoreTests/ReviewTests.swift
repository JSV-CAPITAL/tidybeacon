import Foundation
import XCTest
@testable import CoveCore

final class ReviewTests: XCTestCase {
    private let fm = FileManager.default


    @discardableResult
    private func write(_ home: URL, _ path: String, daysOld: Int = 40) throws -> URL {
        let url = home.appending(path: path, directoryHint: .notDirectory)
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("sample".utf8).write(to: url)
        let date = Date.now.addingTimeInterval(-Double(daysOld) * 86_400)
        try fm.setAttributes([.modificationDate: date], ofItemAtPath: url.path)
        return url
    }

    func testCleanupHonorsAgeFileTypesAndTopLevelDownloadsOnly() throws {
        let home = try fixture()
        let cache = try write(home, "Library/Caches/Example/nested/image", daysOld: 31)
        try write(home, "Library/Caches/Example/new", daysOld: 29)
        for name in ["store.DB", "store.sqlite", "store.sqlite-wal", "store.sqlite-shm", "data-journal", "config.plist", "a.lock"] {
            try write(home, "Library/Caches/Example/" + name)
        }
        let log = try write(home, "Library/Logs/Example/archive.LOG.GZ")
        try write(home, "Library/Logs/Example/debug.log", daysOld: 29)
        try write(home, "Library/Logs/Example/notes.txt")
        let installer = try write(home, "Downloads/Setup.DMG", daysOld: 8)
        try write(home, "Downloads/Fresh.pkg", daysOld: 6)
        try write(home, "Downloads/nested/Setup.pkg")
        try write(home, "Downloads/other.zip")

        let report = try CoveCore.Scanner(home: home).scan(.cleanup)
        XCTAssertTrue(report.issues.isEmpty)
        XCTAssertEqual(report.groups.map(\.kind), [.caches, .logs, .installers])
        XCTAssertEqual(report.groups.flatMap(\.files).map(\.url), [cache, log, installer])
    }

    func testQuickCleanupCannotSplitBrowserCaches() throws {
        let home = try fixture()
        let scanner = CoveCore.Scanner(home: home)
        for path in ["Firefox/Profiles/f.default-release/cache2/entries/old", "Google/Chrome/Default/Cache/Cache_Data/old"] {
            let file = try write(home, "Library/Caches/" + path)
            XCTAssertFalse(scanner.permitsMove(from: file.deletingLastPathComponent(), scope: .cleanup))
        }
        XCTAssertTrue(try scanner.scan(.cleanup).groups.isEmpty)
    }

    func testSharedDownloadsWalkMatchesShallowCleanupAndKeepsNestedFilesSeparate() throws {
        let home = try fixture()
        let valid = try write(home, "Downloads/setup.pkg")
        let nested = try write(home, "Downloads/Nested/other.dmg")
        let ignored = try write(home, "Downloads/ignored.pkg")
        try write(home, "Downloads/unfinished.dmg")
        try write(home, "Downloads/unfinished.dmg.aria2")
        try write(home, "Downloads/fresh.dmg", daysOld: 1)
        try write(home, "Library/Caches/rebuild")
        try write(home, "Library/Logs/old.log")
        var scanner = CoveCore.Scanner(home: home)
        scanner.ignored.insert(ignored)
        let shallow = try scanner.scan(.cleanup)
        let combined = try scanner.smartScan { phase, _ in
            XCTAssertNotEqual(phase, Kind.installers.rawValue, "Repeated the shallow Downloads walk")
        }
        XCTAssertEqual(combined.cleanup.groups.flatMap(\.files), shallow.groups.flatMap(\.files))
        XCTAssertEqual(combined.cleanup.groups.filter { $0.kind == .installers }.flatMap(\.files).map(\.url), [valid])
        XCTAssertEqual(combined.cleanup.examined, shallow.examined)
        XCTAssertEqual(combined.cleanup.ignored, shallow.ignored)
        XCTAssertEqual(combined.cleanup.excluded, shallow.excluded)
        XCTAssertEqual(combined.cleanup.skipped, 0)
        XCTAssertTrue(try XCTUnwrap(combined.downloads).files.contains { $0.url == nested })
        try write(home, "Downloads/.git")
        let blocked = try scanner.smartScan()
        XCTAssertNil(blocked.downloads)
        XCTAssertEqual(blocked.cleanup.skipped, 1)
        XCTAssertFalse(blocked.cleanup.groups.contains { $0.kind == .installers })
    }

    func testSharedDownloadsHandlesEmptyIgnoredAndReplacedRoots() throws {
        let home = try fixture()
        var scanner = CoveCore.Scanner(home: home)
        let folder = scanner.downloadsRoot
        for path in [folder, home.appending(path: "Library/Logs"), home.appending(path: "Library/Caches")] {
            try fm.createDirectory(at: path, withIntermediateDirectories: true)
        }
        let empty = try scanner.smartScan()
        XCTAssertEqual(empty.cleanup.skipped, 0)
        XCTAssertEqual(empty.cleanup.excluded, 0)
        XCTAssertEqual(empty.downloads?.files.count, 0)
        try write(home, "Downloads/inside/archive.dmg")
        scanner.ignored.insert(folder)
        let skipped = try scanner.smartScan()
        XCTAssertEqual(skipped.cleanup.ignored, 1)
        XCTAssertEqual(skipped.cleanup.skipped, 0)
        XCTAssertNil(skipped.downloads)
        scanner.ignored.remove(folder)
        XCTAssertThrowsError(try scanner.smartScan(fileFolders: [folder], includeSimilar: false, copySelection: .oldest,
            previous: nil, tools: [.cleanup, .files], completed: { check in
                guard check.id == .cleanup else { return }
                try self.fm.moveItem(at: folder, to: home.appending(path: "previous"))
                try self.write(home, "Downloads/inside/new.dmg")
            }, progress: { _, _ in })) { error in
                XCTAssertEqual(error as? ScanError, .changedFolder)
            }
    }

    func testFolderScanRejectsProtectedRootsAndPrunesNestedEntries() throws {
        let home = try fixture()
        let root = home.appending(path: "Photos", directoryHint: .isDirectory)
        let safe = try write(root, "album/photo.jpg")
        try write(root, ".hidden")
        let hard = try write(root, "original")
        try fm.linkItem(at: hard, to: root.appending(path: "hard-link"))
        try fm.createSymbolicLink(at: root.appending(path: "link"), withDestinationURL: safe)
        try fm.createSymbolicLink(at: root.appending(path: "loop"), withDestinationURL: root)
        try write(root, "project/.git")
        let excluded = [".private", "Library", "Applications", "vendor", "node_modules", "DerivedData", "Example.app", "project"]
        for name in excluded { try write(root, name + "/nested/file") }

        let scanner = CoveCore.Scanner(home: home)
        let report = try scanner.scan(.space(root))
        XCTAssertEqual(report.files.map(\.url), [safe])
        XCTAssertNil(TrashPlan(report: report, selection: [safe]))
        XCTAssertThrowsError(try scanner.scan(.space(home)))
        XCTAssertThrowsError(try scanner.scan(.duplicates(root.appending(path: "loop"))))
        for name in excluded {
            XCTAssertThrowsError(try scanner.scan(.space(root.appending(path: name + "/nested"))), name)
        }
    }

    func testDuplicatePlanRequiresOneUnchangedKeeper() throws {
        let home = try fixture()
        let root = home.appending(path: "Photos", directoryHint: .isDirectory)
        let keeper = try write(root, "keeper")
        let first = try write(root, "first")
        let second = try write(root, "nested/second")
        let report = try CoveCore.Scanner(home: home).scan(.duplicates(root))
        XCTAssertNil(TrashPlan(report: report, selection: []))
        XCTAssertNil(TrashPlan(report: report, selection: [first, second, keeper]))
        XCTAssertNil(TrashPlan(report: report, selection: [first, root.appending(path: "unknown")]))
        let plan = try XCTUnwrap(TrashPlan(report: report, selection: [first, second]))
        XCTAssertEqual(plan.keepers[first]?.url, keeper)
        XCTAssertEqual(plan.keepers[second]?.url, keeper)

        try Data("edited".utf8).write(to: keeper, options: .atomic)
        let receipts = plan.execute { _ in XCTFail("Keeper was replaced") }
        XCTAssertEqual(receipts.compactMap(\.failure).count, 2)
    }

    func testFileReplacementAndSymlinkedParentInvalidatePlan() throws {
        let home = try fixture()
        let file = try write(home, "Library/Logs/file.log")
        let nested = try write(home, "Library/Logs/app/nested.log")
        let report = try CoveCore.Scanner(home: home).scan(.cleanup)
        let plan = try XCTUnwrap(TrashPlan(report: report, selection: [file, nested]))

        try Data("sample".utf8).write(to: file, options: .atomic)
        let parent = nested.deletingLastPathComponent()
        let relocated = home.appending(path: "relocated")
        try fm.moveItem(at: parent, to: relocated)
        try fm.createSymbolicLink(at: parent, withDestinationURL: relocated)
        XCTAssertNil(FileItem.capture(nested))
        let receipts = plan.execute { _ in XCTFail("Path changed after review") }
        XCTAssertEqual(receipts.compactMap(\.failure).count, 2)
    }

    func testPartialFailureReportsEachOutcomeAndContinues() throws {
        let home = try fixture()
        let a = try write(home, "Downloads/a.pkg")
        let b = try write(home, "Downloads/b.pkg")
        let report = try CoveCore.Scanner(home: home).scan(.cleanup)
        let plan = try XCTUnwrap(TrashPlan(report: report, selection: [a, b]))
        let blocked = try XCTUnwrap(plan.files.first?.url)
        let destination = home.appending(path: "moved")
        var completed = 0
        let receipts = plan.execute(progress: { completed = $0 }) { url in
            if url == blocked { throw CocoaError(.fileWriteNoPermission) }
            try fm.moveItem(at: url, to: destination)
        }
        XCTAssertEqual(completed, 2)
        XCTAssertEqual(receipts.map(\.file), plan.files)
        XCTAssertEqual(receipts.map { $0.failure != nil }, [true, false])
        XCTAssertTrue(fm.fileExists(atPath: blocked.path))
        XCTAssertTrue(fm.fileExists(atPath: destination.path))
    }
}

extension ReviewTests {
    func testFolderCoverageCrossFolderDuplicatesAndRescanNeverBroadenDownloads() throws {
        let home = try fixture()
        let original = try write(home, "Documents/Nested/original.txt", daysOld: 130)
        let copy = try write(home, "Downloads/copy.txt", daysOld: 10)
        let ignored = try write(home, "Documents/skip.txt")
        try write(home, "Documents/unfinished.part")
        try write(home, "Documents/Family.photoslibrary/item")
        try write(home, "Documents/Project/.git")
        try write(home, "Documents/Project/notes.txt")
        let nested = original.deletingLastPathComponent()
        let docs = nested.deletingLastPathComponent()
        let downloads = copy.deletingLastPathComponent()
        var scanner = CoveCore.Scanner(home: home)
        scanner.ignored.insert(ignored)
        let result = try scanner.smartScan(fileFolders: [nested, docs, downloads, docs])
        XCTAssertEqual(result.coverage.count, 3)
        XCTAssertEqual(result.coverage.last?.status, "Included above")
        XCTAssertEqual(result.coverage.first?.excluded, 3)
        XCTAssertEqual(result.coverage.first?.ignored, 1)
        XCTAssertEqual(result.coverage.first?.files, 1)
        XCTAssertNil(result.similar)
        let files = try XCTUnwrap(result.files)
        let copies = try XCTUnwrap(result.duplicates)
        XCTAssertEqual(files.roots, [docs, downloads])
        XCTAssertEqual(files.files.count, 2)
        XCTAssertEqual(result.largeOrOld.count, 1)
        XCTAssertEqual(result.allDownloads?.files.map(\.url), [copy])
        XCTAssertEqual(copies.groups.first?.files.map(\.url), [original, copy])
        XCTAssertNil(TrashPlan(report: copies, selection: [original, copy]))
        let plan = try XCTUnwrap(TrashPlan(report: copies, selection: [copy]))
        XCTAssertNil(plan.execute { XCTAssertEqual($0, copy) }.first?.failure)
        XCTAssertNil(try XCTUnwrap(TrashPlan(report: files, selection: [original])).execute { _ in }.first?.failure)
        let extra = try write(home, "Downloads/extra.txt")
        XCTAssertEqual(Set(try scanner.rescan(files).files.map(\.url)), [original, copy, extra])
        XCTAssertEqual(try scanner.rescan(copies).groups.first?.files.count, 3)
        try write(home, "Documents/Nested/original.txt.aria2")
        XCTAssertNotNil(plan.execute { _ in XCTFail("The retained transfer is in progress") }.first?.failure)
        try fm.removeItem(at: original.appendingPathExtension("aria2"))
        try write(home, "Documents/Nested/.git")
        XCTAssertNotNil(plan.execute { _ in XCTFail("The retained copy is now in a protected folder") }.first?.failure)
    }

    func testSmartCleanupPersonalFilesRequireManualSelectionAndRecheckFolderIdentity() throws {
        let home = try fixture()
        let first = try write(home, "Documents/Inner/first.txt", daysOld: 110)
        let second = try write(home, "Documents/Inner/second.txt", daysOld: 100)
        let unique = try write(home, "Documents/Inner/report.pdf", daysOld: 130)
        let installer = try write(home, "Documents/application.dmg", daysOld: 130)
        for url in [unique, installer] {
            try Data(url.lastPathComponent.utf8).write(to: url)
            try fm.setAttributes([.modificationDate: Date.now - 130 * 86_400], ofItemAtPath: url.path)
        }
        try write(home, "Downloads/other.pkg")
        let root = installer.deletingLastPathComponent()
        let scan = try CoveCore.Scanner(home: home).smartScan(fileFolders: [root])
        XCTAssertNil(scan.downloads)
        XCTAssertFalse(scan.cleanup.groups.contains { $0.kind == .installers })
        let cleanup = try SmartCleanup(smart: scan, browsers: [], mail: [])
        XCTAssertEqual(cleanup.sections.map(\.id), [.personalCopies, .largeFiles])
        XCTAssertFalse(cleanup.sections.contains { $0.id.recommended })
        XCTAssertEqual(cleanup.sections.flatMap(\.items).map(\.url), [second, unique])
        XCTAssertNil(cleanup.plan(selecting: [first, second]))
        let plan = try XCTUnwrap(cleanup.plan(selecting: [second, unique]))
        var moved = Set<URL>()
        let records = plan.execute(ignoring: .init(), browsers: BrowserStorage(home: home), xcode: XcodeStorage(home: home),
            mail: MailDownloads(home: home), isRunning: { _ in false }, xcodeIsBusy: { false }, shouldStop: { false },
            progress: { _, _ in }, moveFile: { moved.insert($0); return nil }, moveFolder: { _ in XCTFail("Unexpected folder move"); return nil })
        XCTAssertTrue(records.allSatisfy { !$0.failed })
        XCTAssertEqual(moved, [second, unique])

        let stale = try XCTUnwrap(TrashPlan(report: XCTUnwrap(scan.files), selection: [unique]))
        let previous = home.appending(path: "Previous")
        try fm.moveItem(at: root, to: previous)
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        try fm.moveItem(at: previous.appending(path: "Inner"), to: root.appending(path: "Inner"))
        XCTAssertTrue(stale.files[0].isCurrent())
        XCTAssertNotNil(stale.execute { _ in XCTFail("The scan root was replaced") }.first?.failure)
    }

    func testIgnoredDownloadCannotReturnViaSmartScanOrStalePlan() throws {
        let home = try fixture()
        let first = try write(home, "Downloads/Private/one.pkg", daysOld: 120)
        let second = try write(home, "Downloads/two.pkg", daysOld: 120)
        let log = try write(home, "Library/Logs/private.log")
        let index = try write(home, "Library/Developer/Xcode/DerivedData/ModuleCache.noindex/entry")
        try fm.setAttributes([.modificationDate: Date(timeIntervalSince1970: 20)], ofItemAtPath: index.deletingLastPathComponent().path)
        var scanner = CoveCore.Scanner(home: home)
        let initial = try scanner.smartScan()
        let files = try XCTUnwrap(initial.allDownloads)
        let copies = try XCTUnwrap(initial.duplicates)
        XCTAssertEqual(files.scope, .downloads)
        XCTAssertEqual(initial.xcode.count, 1)
        let stale = try XCTUnwrap(TrashPlan(report: files, selection: [first]))
        let staleKeeper = try XCTUnwrap(TrashPlan(report: copies, selection: [second]))
        scanner.ignored.insert(first.deletingLastPathComponent())
        scanner.ignored.insert(log)
        scanner.ignored.insert(index)
        for plan in [stale, staleKeeper] {
            XCTAssertNotNil(plan.execute(ignoring: scanner.ignored) { _ in XCTFail("Excluded path") }.first?.failure)
        }
        XCTAssertTrue(copies.excluding(scanner.ignored).groups.isEmpty)
        XCTAssertEqual(files.excluding(scanner.ignored).files.map(\.url), [second])
        let filtered = try scanner.smartScan()
        XCTAssertEqual(filtered.allDownloads?.files.map(\.url), [second])
        XCTAssertEqual(filtered.downloads?.ignored, 1)
        XCTAssertEqual(filtered.largeOrOld.count, 1)
        XCTAssertEqual(filtered.cleanup.groups.flatMap(\.files).map(\.url), [second])
        XCTAssertTrue(try XCTUnwrap(filtered.duplicates).groups.isEmpty)
        XCTAssertTrue(filtered.xcode.isEmpty)
        scanner.ignored.insert(second.deletingLastPathComponent())
        XCTAssertNil(try scanner.smartScan().allDownloads)
        XCTAssertTrue(try scanner.scan(.downloads).files.isEmpty)
        XCTAssertTrue(try scanner.scan(.space(first.deletingLastPathComponent())).files.isEmpty)
    }

    func testDatabaseTreesAndNewlyProtectedFoldersAreKept() throws {
        let home = try fixture()
        let cache = try write(home, "Library/Caches/App/preview")
        let log = try write(home, "Library/Logs/App/error.log")
        for name in ["CURRENT", "MANIFEST-123", "00001.log", "00002.sst", "children/preview"] {
            try write(home, "Library/Caches/Database/" + name)
        }
        try write(home, "Downloads/.git")
        try write(home, "Downloads/old.dmg")
        let report = try CoveCore.Scanner(home: home).scan(.cleanup)
        XCTAssertEqual(report.groups.flatMap(\.files).map(\.url), [cache, log])
        let plan = try XCTUnwrap(TrashPlan(report: report, selection: [cache, log]))
        try write(home, "Library/Caches/App/CURRENT")
        try write(home, "Library/Logs/App/.git")
        let results = plan.execute { _ in XCTFail("Newly protected location") }
        XCTAssertEqual(results.compactMap(\.failure).count, 2)
    }
}

extension ReviewTests {
    func testLargeFileThresholdsUseAllocatedBlocksWithoutCreatingLargeFiles() throws {
        let url = try write(fixture(), "recent.bin", daysOld: 1)
        var info = try XCTUnwrap(metadata(url))
        info.st_size = 2_000_000_000
        info.st_blocks = 195_312
        let sparse = try XCTUnwrap(FileItem(url, info: info))
        XCTAssertFalse(FileQuery.Filter.candidates.includes(sparse, on: .now))
        info.st_blocks += 1
        let large = try XCTUnwrap(FileItem(url, info: info))
        XCTAssertTrue(FileQuery.Filter.candidates.includes(large, on: .now))
        XCTAssertTrue(FileQuery.Filter.large.includes(large, on: .now))
        XCTAssertFalse(FileQuery.Filter.huge.includes(large, on: .now))
        info.st_blocks = 1_953_125
        XCTAssertTrue(FileQuery.Filter.huge.includes(try XCTUnwrap(FileItem(url, info: info)), on: .now))
    }

    func testSmartScanReusesDownloadsAndKeepsFileReviewScoped() throws {
        let home = try fixture()
        let root = home.appending(path: "Downloads", directoryHint: .isDirectory)
        let cache = try write(home, "Library/Caches/Example/preview")
        let log = try write(home, "Library/Logs/old.log")
        let first = try write(root, "old.txt", daysOld: 100)
        let second = try write(root, "recent.txt", daysOld: 5)
        try write(root, ".hidden")
        let derived = "Library/Developer/Xcode/DerivedData/Example-project"
        try write(home, derived + "/info.plist")
        let index = try write(home, derived + "/Index.noindex/data").deletingLastPathComponent()
        try fm.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -10 * 86_400)], ofItemAtPath: index.path)
        let result = try CoveCore.Scanner(home: home).smartScan()
        XCTAssertEqual(result.cleanup.groups.flatMap(\.files).map(\.url), [cache, log])
        XCTAssertEqual(result.xcode.map(\.url), [index])
        let files = try XCTUnwrap(result.downloads)
        let copies = try XCTUnwrap(result.duplicates)
        XCTAssertEqual(files.examined, copies.examined)
        XCTAssertEqual(files.files.count, 2)
        XCTAssertEqual(result.largeOrOld.count, 1)
        XCTAssertEqual(result.largeOrOld.bytes, FileItem.capture(first)?.allocated)
        XCTAssertEqual(copies.groups.first?.files.map(\.url), [first, second])
        XCTAssertNil(TrashPlan(report: files, selection: [cache]))
        XCTAssertNil(TrashPlan(report: copies, selection: [first, second]))
        let plan = try XCTUnwrap(TrashPlan(report: files, selection: [first]))
        var moved: [URL] = []
        XCTAssertNil(plan.execute { moved.append($0) }.first?.failure)
        XCTAssertEqual(moved, [first])
        try write(root, ".git")
        XCTAssertNotNil(plan.execute { _ in XCTFail("Now a repository") }.first?.failure)
        let partial = try CoveCore.Scanner(home: home).smartScan()
        XCTAssertNil(partial.downloads)
        XCTAssertNil(partial.duplicates)
        XCTAssertFalse(partial.cleanup.groups.isEmpty)
    }

    func testSmartSuggestionsCountEligibleFilesOnceAndRequireAnExplicitSelection() throws {
        let home = try fixture()
        let log = try write(home, "Library/Logs/archive.log")
        let cache = try write(home, "Library/Caches/Example/thumbnail")
        let original = try write(home, "Downloads/old.txt", daysOld: 120)
        let copy = try write(home, "Downloads/Folder/copy.txt", daysOld: 5)
        let installer = try write(home, "Downloads/Setup.dmg")
        let renamed = try write(home, "Downloads/renamed.zip")
        for file in [installer, renamed] {
            try Data("installer".utf8).write(to: file)
            try fm.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -10 * 86_400)], ofItemAtPath: file.path)
        }
        let single = try write(home, "Downloads/only.txt")
        try Data("unique".utf8).write(to: single)
        let report = try CoveCore.Scanner(home: home).smartScan()
        XCTAssertEqual(report.duplicates?.groups.count, 2)
        XCTAssertTrue(report.cleanup.groups.contains { $0.kind == .installers })
        XCTAssertEqual(report.suggestions.map(\.id), [.caches, .logs, .copies])
        let picks = report.suggestions.flatMap { $0.files.map(\.url) }
        XCTAssertEqual(picks, [cache, log, copy])
        let plan = try XCTUnwrap(TrashPlan(smart: report, selection: Set(picks)))
        XCTAssertEqual(plan.keepers[copy]?.url, original)
        XCTAssertEqual(plan.bytes, report.suggestions.reduce(0) { $0 + $1.bytes })
        XCTAssertNil(TrashPlan(smart: report, selection: []))
        for invalid in [original, single, installer, renamed] {
            XCTAssertNil(TrashPlan(smart: report, selection: [log, invalid]))
        }
        var moved = [URL]()
        let receipts = plan.execute { moved.append($0) }
        XCTAssertTrue(receipts.allSatisfy { $0.failure == nil })
        XCTAssertEqual(moved, picks)
    }

    func testSmartPlanRevalidatesKeeperAndEachLocationIndependently() throws {
        let home = try fixture()
        let log = try write(home, "Library/Logs/archive.log")
        let cache = try write(home, "Library/Caches/Example/thumbnail")
        let original = try write(home, "Downloads/original.txt")
        let copy = try write(home, "Downloads/Folder/copy.txt", daysOld: 1)
        let scanner = CoveCore.Scanner(home: home)
        let report = try scanner.smartScan()
        let plan = try XCTUnwrap(TrashPlan(smart: report, selection: [copy, cache, log]))
        let excluded = IgnoreList(paths: [original.path, cache.path, log.path])
        XCTAssertTrue(plan.execute(ignoring: excluded) { _ in XCTFail("Excluded item") }.allSatisfy { $0.failure != nil })
        try write(home, "Library/Caches/Example/LOCK")
        try write(home, "Downloads/Folder/.git")
        var moved = [URL]()
        let results = plan.execute { moved.append($0) }
        XCTAssertEqual(moved, [log])
        XCTAssertEqual(results.filter { $0.failure != nil }.count, 2)
        try fm.removeItem(at: home.appending(path: "Downloads/Folder/.git"))
        try Data("changed".utf8).write(to: original, options: .atomic)
        let one = try XCTUnwrap(TrashPlan(smart: report, selection: [copy]))
        XCTAssertNotNil(one.execute { _ in XCTFail("Keeper changed") }.first?.failure)
        let partial = try scanner.smartScan()
        XCTAssertEqual(partial.suggestions.map(\.id), [.logs])
    }

    func testFileFiltersUseModificationDatesAndAllowExplicitReviewOfSmallerFiles() async throws {
        let home = try fixture()
        let root = home.appending(path: "Files", directoryHint: .isDirectory)
        let old = try write(root, "Very old.txt", daysOld: 366)
        let mid = try write(root, "Archive/old.txt", daysOld: 100)
        let recent = try write(root, "Archive/recent.txt", daysOld: 4)
        let report = try CoveCore.Scanner(home: home).scan(.files(root))
        var query = FileQuery()
        query.order = .oldest
        let candidates = await query.results(in: report)
        XCTAssertEqual(candidates.map(\.url), [old, mid])
        query.filter = .year
        let year = await query.results(in: report)
        XCTAssertEqual(year.map(\.url), [old])
        query.filter = .all
        query.order = .newest
        query.search = "ARCHIVE/"
        let filtered = await query.results(in: report)
        XCTAssertEqual(filtered.map(\.url), [recent, mid])
        query.filter = .large
        let large = await query.results(in: report)
        XCTAssertTrue(large.isEmpty)
        let plan = try XCTUnwrap(TrashPlan(report: report, selection: [recent]))
        try Data("changed".utf8).write(to: recent, options: .atomic)
        XCTAssertNotNil(plan.execute { _ in XCTFail("Replaced file") }.first?.failure)
    }

    func testCancelledSmartScanDoesNotPublishPartialResults() async throws {
        let home = try fixture()
        let scan = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try CoveCore.Scanner(home: home).smartScan()
        }
        do { _ = try await scan.value; XCTFail("Cancelled scan returned") }
        catch is CancellationError {}
    }
}
