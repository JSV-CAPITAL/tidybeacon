import Foundation
import XCTest
@testable import CoveCore

final class CleanupRetryTests: XCTestCase {
    func testWrappedTransientTrashErrors() {
        func reason(_ code: Int32) -> FileUseFailure? {
            let underlying = NSError(domain: NSPOSIXErrorDomain, code: Int(code))
            return FileUseFailure.moving(NSError(domain: NSCocoaErrorDomain, code: NSFileWriteUnknownError,
                                                userInfo: [NSUnderlyingErrorKey: underlying]))
        }
        XCTAssertEqual(reason(EBUSY), .moveBusy)
        XCTAssertEqual(reason(ENOSPC), .trashFull)
        XCTAssertNil(reason(ENOENT))
    }

    private func fileReview(_ group: CleanupRetry, home: URL, ignored: IgnoreList = .init(),
                            folders: [URL] = []) throws -> TrashPlan? {
        let review = try group.review(ignoring: ignored, history: nil,
                                      applications: Applications(home: home, applications: home.appending(path: "Apps")),
                                      isRunning: { _ in false }, isKnown: { _ in false }, smartFolders: folders)
        guard case .trash(let plan, _) = review else { return nil }
        return plan
    }

    func testChangedTransferRequiresFreshUnselectedInventoryAfterRelaunch() async throws {
        let home = try fixture()
        let scanner = CoveCore.Scanner(home: home)
        let folder = scanner.downloadsRoot
        let fm = FileManager.default
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        try fm.createDirectory(at: home.appending(path: "Library/Application Support"), withIntermediateDirectories: true)
        let one = folder.appending(path: "one.pdf")
        let two = folder.appending(path: "two.pdf")
        for url in [one, two] { try Data(url.path.utf8).write(to: url) }
        let plan = try XCTUnwrap(TrashPlan(report: scanner.scan(.downloads), selection: [one, two]))
        let marker = one.appendingPathExtension("aria2")
        try Data().write(to: marker)
        let results = plan.execute { XCTAssertEqual($0, two) }.map(ActivityRecord.file)
        let groups = CleanupRetry.trash(plan, results: results)
        var history = await ActivityHistory.load(home: home)
        history = await history.adding(results, retries: groups)
        history = await ActivityHistory.load(home: home)
        let group = try XCTUnwrap(history.cleanupRetries.first)
        XCTAssertEqual(group.items.map(\.url), [one])
        XCTAssertEqual(group.items.first?.reason, .transferring)
        XCTAssertNil(try fileReview(group, home: home))
        XCTAssertNil(try group.rescan(home: home, ignoring: .init(), smartFolders: []))
        try fm.removeItem(at: marker)
        XCTAssertEqual(try fileReview(group, home: home)?.files.map(\.url), [one])
        try Data("completed".utf8).write(to: one, options: .atomic)
        XCTAssertNil(try fileReview(group, home: home))
        let report = try XCTUnwrap(group.rescan(home: home, ignoring: .init(), smartFolders: []))
        XCTAssertEqual(report.scope, .downloads)
        XCTAssertTrue(report.targetedRescan)
        XCTAssertEqual(report.examined, 1)
        XCTAssertEqual(report.files.map(\.url), [one])
        XCTAssertNil(TrashPlan(report: report, selection: []))
        XCTAssertNil(try group.rescan(home: home, ignoring: IgnoreList(paths: [one.path]), smartFolders: []))
        let old = home.appending(path: "previous", directoryHint: .isDirectory)
        try fm.moveItem(at: folder, to: old)
        try fm.createDirectory(at: folder, withIntermediateDirectories: false)
        try Data("new".utf8).write(to: one)
        XCTAssertNil(try group.rescan(home: home, ignoring: .init(), smartFolders: []))
    }

    func testRetryLocksOriginalKeeperAndRechecksItAtMove() throws {
        let home = try fixture()
        let scanner = CoveCore.Scanner(home: home)
        let folder = scanner.downloadsRoot
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let remove = folder.appending(path: "remove.txt")
        let keep = folder.appending(path: "keep.txt")
        for file in [remove, keep] { try Data("same".utf8).write(to: file) }
        let plan = try XCTUnwrap(TrashPlan(report: scanner.scan(.duplicates(folder)), selection: [remove]))
        let ref = try XCTUnwrap(TrashRetry(XCTUnwrap(plan.files.first), category: .copies, plan: plan))
        XCTAssertNil(try TrashRetry.inventory([ref], category: .files, home: home, ignored: .init(),
                                              smart: false, folders: [], requireSameFile: false, now: .now))
        let marker = keep.appendingPathExtension("aria2")
        try Data().write(to: marker)
        let results = plan.execute { _ in XCTFail("Incomplete keeper") }.map(ActivityRecord.file)
        let group = try XCTUnwrap(CleanupRetry.trash(plan, results: results).first)
        XCTAssertEqual(group.items.first?.reason, .keeperTransferring)
        XCTAssertNil(try fileReview(group, home: home))
        try FileManager.default.removeItem(at: marker)
        XCTAssertNil(try fileReview(group, home: home, ignored: IgnoreList(paths: [keep.path])))
        let ready = try XCTUnwrap(fileReview(group, home: home))
        XCTAssertEqual(ready.keepers[remove]?.url, keep)
        XCTAssertFalse(group.canRescanPaths)
        try Data("same".utf8).write(to: keep, options: .atomic)
        XCTAssertNotNil(ready.execute { _ in XCTFail("Keeper replaced") }.first?.failure)
        XCTAssertNil(try fileReview(group, home: home))
    }

    func testMixedSingleFileNeedsReviewAndCannotReplay() async throws {
        let home = try fixture()
        let folder = home.appending(path: "Documents", directoryHint: .isDirectory)
        let file = folder.appending(path: "archive.txt")
        let fm = FileManager.default
        for dir in [folder, home.appending(path: "Library/Application Support")] {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        try Data("personal".utf8).write(to: file)
        try fm.setAttributes([.modificationDate: Date(timeIntervalSince1970: 10)], ofItemAtPath: file.path)
        let smart = try CoveCore.Scanner(home: home).smartScan(fileFolders: [folder])
        let cleanup = try SmartCleanup(smart: smart, browsers: [], mail: [])
        let plan = try XCTUnwrap(CarePlan(cleanup: cleanup.plan(selecting: [file]), helpers: [], refresh: true, upgrades: []))
        let history = await ActivityHistory.load(home: home)
        _ = try await history.planning(plan, before: nil)
        let saved = await ActivityHistory.load(home: home)
        let group = try XCTUnwrap(saved.remaining.first?.groups.first)
        XCTAssertEqual(saved.itinerary?.batch, saved.remaining.first?.id)
        XCTAssertNotNil(try fileReview(group, home: home, folders: [folder]))
        XCTAssertNil(try fileReview(group, home: home))
        let marker = try saved.startBatch(source: "Activity", planned: 1, resuming: group)
        let entry = ActivityRecord(.trash, title: "Simulated block", detail: file.path, failure: "Busy")
        marker.record(entry)
        _ = await saved.adding([entry], completing: marker)
        let after = await ActivityHistory.load(home: home)
        XCTAssertEqual(after.itinerary?.blocked, 1)
        XCTAssertEqual(after.itinerary?.steps.first?.state, .pending)
        XCTAssertFalse(after.containsRemaining(group))
        XCTAssertTrue(fm.fileExists(atPath: file.path))
        let cleared = try await after.reservingStep(nil)
        XCTAssertNil(cleared.itinerary)
        XCTAssertEqual(cleared.records.count, 1)
    }

    func testSmartPersonalFilesRespectCurrentScopeProtectionAndTransferStatus() throws {
        let home = try fixture()
        let folder = home.appending(path: "Documents", directoryHint: .isDirectory)
        let file = folder.appending(path: "archive.txt")
        let fm = FileManager.default
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("personal".utf8).write(to: file)
        try fm.setAttributes([.modificationDate: Date(timeIntervalSince1970: 10)], ofItemAtPath: file.path)
        let smart = try CoveCore.Scanner(home: home).smartScan(fileFolders: [folder])
        let cleanup = try SmartCleanup(smart: smart, browsers: [], mail: [])
        let plan = try XCTUnwrap(cleanup.plan(selecting: [file]))
        let original = try XCTUnwrap(plan.filePlans.first)
        let results = original.execute { _ in throw CocoaError(.fileWriteNoPermission) }.map(ActivityRecord.file)
        let group = try XCTUnwrap(CleanupRetry.smart(plan, results: results).first)
        XCTAssertEqual(group.items.first?.reason, .movePermission)
        XCTAssertNil(try fileReview(group, home: home))
        let ready = try XCTUnwrap(fileReview(group, home: home, folders: [folder]))
        XCTAssertEqual(ready.files.map(\.url), [file])
        try Data().write(to: file.appendingPathExtension("aria2"))
        XCTAssertEqual(ready.execute { _ in XCTFail("Transfer resumed") }.first?.fileUseFailure, .transferring)
        try fm.removeItem(at: file.appendingPathExtension("aria2"))
        try Data().write(to: folder.appending(path: ".git"))
        XCTAssertNil(try fileReview(group, home: home, folders: [folder]))
        XCTAssertNil(try group.rescan(home: home, ignoring: .init(), smartFolders: [folder]))
        XCTAssertNotNil(ready.execute { _ in XCTFail("Repository marker") }.first?.failure)
    }

    private func sample() throws -> (URL, [ToolItem], [ActivityRecord]) {
        let home = try fixture()
        let fm = FileManager.default
        for folder in ["Library/Application Support", "Downloads"] {
            try fm.createDirectory(at: home.appending(path: folder), withIntermediateDirectories: true)
        }
        for name in ["first", "second", "last"] {
            try Data(name.utf8).write(to: home.appending(path: "Downloads/\(name).pkg.crdownload"))
        }
        let storage = AdvancedStorage(home: home, now: { Date.now.addingTimeInterval(31 * 86_400) }, simulatorData: { nil })
        let items = try storage.scan(includeManaged: false).entries.compactMap(\.selection)
        guard items.count == 3 else { throw CocoaError(.fileReadUnknown) }
        let results: [ActivityRecord] = [.tool(.held(items[0], .timedOut)), .tool(.held(items[1], .deferred)),
                                         .tool(.held(items[2], .inUse))]
        return (home, items, results)
    }

    private func review(_ group: CleanupRetry, home: URL, ignored: IgnoreList = .init()) throws -> [ToolItem] {
        let apps = Applications(home: home, applications: home.appending(path: "Apps"))
        let review = try group.review(ignoring: ignored, history: nil, applications: apps, isRunning: { _ in false },
                                     isKnown: { _ in false }, now: { Date.now.addingTimeInterval(31 * 86_400) })
        if case .files(.advanced, let items) = review { return items }
        return []
    }

    func testRelaunchPartialRetryDismissAndExpiry() async throws {
        let (home, items, results) = try sample()
        var history = await ActivityHistory.load(home: home)
        history = await history.adding(results, retries: CleanupRetry.files(.advanced, items, results: results))
        history = await history.adding([.init(.upgrade, title: "Unrelated operation")])
        history = await ActivityHistory.load(home: home)
        XCTAssertNil(history.warning)
        let group = try XCTUnwrap(history.cleanupRetries.first)
        XCTAssertEqual(group.items.map(\.reason), [.timedOut, .deferred, .inUse])
        let single = try XCTUnwrap(group.selecting(results[1].id))
        XCTAssertEqual(try review(single, home: home), [items[1]])
        XCTAssertEqual(try review(group, home: home, ignored: IgnoreList(paths: [items[0].url.path])), Array(items.dropFirst()))
        let success = ActivityRecord.tool(ToolReceipt(item: items[1], failure: nil))
        history = await history.adding([success])
        let held: [ActivityRecord] = [.tool(.held(items[0], .permission))]
        history = await history.adding(held, retries: CleanupRetry.files(.advanced, items, results: held))
        history = await ActivityHistory.load(home: home)
        XCTAssertEqual(history.cleanupRetries.flatMap(\.items).map(\.id), [held[0].id, results[2].id])
        history = await history.dismissingRetries([held[0].id])
        history = await ActivityHistory.load(home: home)
        XCTAssertEqual(history.cleanupRetries.flatMap(\.items).map(\.id), [results[2].id])
        history = await ActivityHistory.load(home: home, now: .now.addingTimeInterval(7 * 86_400 + 1))
        XCTAssertTrue(history.cleanupRetries.isEmpty)
        XCTAssertEqual(history.records.count, 6)
        history = try await history.cleared()
        XCTAssertTrue(history.records.isEmpty)
        XCTAssertTrue(items.allSatisfy { $0.isCurrent() })
    }

    func testReplacementAndDamagedRetryHintsCannotAuthorizeChangesOrHideHistory() async throws {
        let (home, items, results) = try sample()
        var history = await ActivityHistory.load(home: home)
        history = await history.adding(results, retries: CleanupRetry.files(.advanced, items, results: results))
        history = await ActivityHistory.load(home: home)
        let group = try XCTUnwrap(history.cleanupRetries.first)
        try Data("replacement".utf8).write(to: items[0].url, options: .atomic)
        XCTAssertEqual(try review(group, home: home), Array(items.dropFirst()))
        let old = home.appending(path: "Original")
        try FileManager.default.moveItem(at: home.appending(path: "Downloads"), to: old)
        try FileManager.default.createSymbolicLink(at: home.appending(path: "Downloads"), withDestinationURL: old)
        XCTAssertTrue(try review(group, home: home).isEmpty)
        let file = home.appending(path: "Library/Application Support/DiskCove/Activity.json")
        var archive = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        archive["retryQueue"] = ["malformed"]
        try JSONSerialization.data(withJSONObject: archive).write(to: file)
        history = await ActivityHistory.load(home: home)
        XCTAssertNil(history.warning)
        XCTAssertEqual(history.records.count, results.count)
        XCTAssertTrue(history.cleanupRetries.isEmpty)
    }
}

extension CleanupRetryTests {
    func testRetryRechecksBusyFileAfterReviewAndIgnoresOldHolder() throws {
        let home = try fixture()
        let scanner = CoveCore.Scanner(home: home)
        let apps = Applications(home: home, applications: home.appending(path: "Applications"))
        try FileManager.default.createDirectory(at: scanner.downloadsRoot, withIntermediateDirectories: true)
        let file = scanner.downloadsRoot.appending(path: "review.pdf")
        let content = Data("preserve".utf8)
        try content.write(to: file)
        let plan = try XCTUnwrap(TrashPlan(report: scanner.scan(.downloads), selection: [file]))
        let held = try FileHandle(forReadingFrom: file)
        let results = plan.execute { _ in XCTFail("Open file moved") }.map(ActivityRecord.file)
        XCTAssertEqual(results.first?.fileUseFailure, .inUse)
        let group = try XCTUnwrap(CleanupRetry.trash(plan, results: results).first)
        func fresh() throws -> (review: CleanupRetry.Review, blocker: CleanupBlocker?)? {
            try group.checkedReview(ignoring: .init(), history: nil, applications: apps,
                                    isRunning: { _ in false }, isKnown: { _ in false },
                                    xcodeIsBusy: { false }, smartFolders: [])
        }
        XCTAssertThrowsError(try fresh()) { XCTAssertEqual($0 as? FileUseFailure, .inUse) }
        try held.close()
        let checked = try XCTUnwrap(fresh())
        XCTAssertNil(checked.blocker)
        guard case .trash(let retry, _) = checked.review else { return XCTFail("Expected one file") }
        let reopened = try FileHandle(forReadingFrom: file)
        defer { try? reopened.close() }
        XCTAssertEqual(retry.execute { _ in XCTFail("Newly busy item moved") }.first?.fileUseFailure, .inUse)
        XCTAssertEqual(try Data(contentsOf: file), content)
        try content.write(to: file, options: .atomic)
        XCTAssertNil(try fresh(), "A replacement cannot inherit a retry")
    }

    func testRetryTimeoutPreventsConfirmationAndMove() throws {
        let home = try fixture()
        let scanner = CoveCore.Scanner(home: home)
        try FileManager.default.createDirectory(at: scanner.downloadsRoot, withIntermediateDirectories: true)
        let file = scanner.downloadsRoot.appending(path: "review.pdf")
        try Data("keep".utf8).write(to: file)
        let plan = try XCTUnwrap(TrashPlan(report: scanner.scan(.downloads), selection: [file]))
        let checks = FileUseChecks()
        try FileUseChecks.$current.withValue(checks) {
            XCTAssertThrowsError(try FileUseChecks.query(["--", file.path], shouldStop: { false },
                                                         stopOnMatch: true, timeout: .zero))
            XCTAssertThrowsError(try FileUseChecks.blocker(at: file, regularFile: true)) {
                XCTAssertEqual($0 as? FileUseFailure, .deferred)
            }
            let results = plan.execute { _ in XCTFail("Deferred item moved") }
            XCTAssertEqual(results.first?.fileUseFailure, .deferred)
        }
    }
}

extension CleanupRetryTests {
    func testSecondFileOpenedDuringBatchStaysInPlace() throws {
        let home = try fixture()
        let scanner = CoveCore.Scanner(home: home)
        try FileManager.default.createDirectory(at: scanner.downloadsRoot, withIntermediateDirectories: true)
        let urls = ["one.txt", "two.txt"].map { scanner.downloadsRoot.appending(path: $0) }
        for file in urls { try Data("unchanged".utf8).write(to: file) }
        let plan = try XCTUnwrap(TrashPlan(report: scanner.scan(.downloads), selection: Set(urls)))
        XCTAssertEqual(plan.files.count, 2)
        let second = try XCTUnwrap(plan.files.last).url
        var handle: FileHandle?
        defer { try? handle?.close() }
        var moved = [URL]()
        let result = plan.execute { file in
            moved.append(file)
            if moved.count == 1 { handle = try FileHandle(forReadingFrom: second) }
        }
        XCTAssertEqual(moved, [plan.files[0].url])
        XCTAssertEqual(result.last?.fileUseFailure, .inUse)
        XCTAssertTrue(FileManager.default.fileExists(atPath: second.path))
    }
}
