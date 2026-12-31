import Foundation
import XCTest
@testable import CoveCore

final class AppRecoveryTests: XCTestCase {
    private let fm = FileManager.default

    private struct Sample {
        let home: URL
        let apps: Applications
        let review: InstalledApp
        let prefs: URL
        let cache: URL

        func move(_ item: URL) throws -> URL? {
            let name = item == review.url ? "Example 2.app" : item.lastPathComponent
            let to = home.appending(path: ".Trash").appending(component: name,
                directoryHint: item.hasDirectoryPath ? .isDirectory : .notDirectory)
            try FileManager.default.moveItem(at: item, to: to)
            return to
        }

        func remove(reset: Bool = false) throws -> [ToolReceipt] {
            let plan = try XCTUnwrap(AppPlan([review], extras: [cache, prefs], reset: reset))
            let results = apps.execute(plan, isRunning: { _ in false }, move: move)
            XCTAssertEqual(results.count, reset ? 2 : 3)
            XCTAssertEqual(results.compactMap(\.failure), [])
            return results
        }
    }

    private func makeFramework(_ home: URL, _ contents: URL) throws {
        let framework = contents.appending(path: "Frameworks/Beacon.framework")
        let version = framework.appending(path: "Versions/A")
        let source = home.appending(path: "Beacon.c")
        try fm.createDirectory(at: version.appending(path: "Resources"), withIntermediateDirectories: true)
        try Data("int beacon(void) { return 1; }".utf8).write(to: source)
        let info = ["CFBundleIdentifier": "org.example.Beacon", "CFBundlePackageType": "FMWK",
                    "CFBundleExecutable": "Beacon", "CFBundleVersion": "1"]
        try PropertyListEncoder().encode(info).write(to: version.appending(path: "Resources/Info.plist"))
        try fm.createSymbolicLink(atPath: framework.path + "/Versions/Current", withDestinationPath: "A")
        for name in ["Beacon", "Resources"] {
            try fm.createSymbolicLink(atPath: framework.path + "/" + name, withDestinationPath: "Versions/Current/" + name)
        }
        let compiler = Process()
        compiler.executableURL = URL(filePath: "/usr/bin/clang")
        compiler.arguments = ["-dynamiclib", "-install_name", "@rpath/Beacon.framework/Versions/A/Beacon",
                              source.path, "-o", version.appending(path: "Beacon").path]
        try compiler.run()
        compiler.waitUntilExit()
        XCTAssertEqual(compiler.terminationStatus, 0)
        let sign = Process()
        sign.executableURL = URL(filePath: "/usr/bin/codesign")
        sign.arguments = ["--force", "--sign", "-", "--timestamp=none", framework.path]
        try sign.run()
        sign.waitUntilExit()
        XCTAssertEqual(sign.terminationStatus, 0)
    }

    private func sample(signed: Bool = true, framework: Bool = false, id: String = "org.example.Fixture",
                        sandboxed: Bool = false, signingID: String? = nil) throws -> Sample {
        let home = try fixture()
        let system = home.appending(path: "Shared", directoryHint: .isDirectory)
        let bundle = home.appending(path: "Applications/Example.app", directoryHint: .isDirectory)
        let contents = bundle.appending(path: "Contents")
        let prefs = home.appending(path: "Library/Preferences/\(id).plist", directoryHint: .notDirectory)
        let cache = home.appending(path: "Library/Caches/\(id)", directoryHint: .isDirectory)
        for folder in [system, home.appending(path: ".Trash"), home.appending(path: "Library/Application Support"),
                       contents.appending(path: "MacOS"), prefs.deletingLastPathComponent(), cache] {
            try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        let info = ["CFBundleIdentifier": id, "CFBundlePackageType": "APPL", "CFBundleExecutable": "Example"]
        try PropertyListEncoder().encode(info).write(to: contents.appending(path: "Info.plist"))
        try fm.copyItem(at: URL(filePath: "/usr/bin/true"), to: contents.appending(path: "MacOS/Example"))
        try Data("private setting".utf8).write(to: prefs)
        try Data("cache".utf8).write(to: cache.appending(path: "data"))
        if framework { try makeFramework(home, contents) }
        if signed {
            let sign = Process()
            sign.executableURL = URL(filePath: "/usr/bin/codesign")
            var arguments = ["--force", "--sign", "-", "--timestamp=none"]
            if sandboxed {
                let entitlements = home.appending(path: "entitlements.plist")
                let encoder = PropertyListEncoder()
                encoder.outputFormat = .xml
                try encoder.encode(["com.apple.security.app-sandbox": true]).write(to: entitlements)
                arguments += ["--entitlements", entitlements.path]
            }
            if let signingID { arguments += ["--identifier", signingID] }
            sign.arguments = arguments + [bundle.path]
            try sign.run()
            sign.waitUntilExit()
            XCTAssertEqual(sign.terminationStatus, 0)
        }
        let apps = Applications(home: home, applications: system)
        let review = try apps.prepare(XCTUnwrap(apps.scan().apps.first))
        return Sample(home: home, apps: apps, review: review, prefs: prefs, cache: cache)
    }

    private func graphicsCache(_ root: URL) throws -> URL {
        let cache = root.appending(path: "GPUCache", directoryHint: .isDirectory)
        try fm.createDirectory(at: cache, withIntermediateDirectories: true)
        for name in ["index", "data_0"] { try Data("cache".utf8).write(to: cache.appending(path: name)) }
        return cache
    }

    func testSignedAdvancedCacheBindsOwnerAndRestoresOnlyGeneratedContent() throws {
        let s = try sample(id: "com.insomnia.app")
        let root = s.apps.supportFolder("Insomnia")
        let cache = try graphicsCache(root)
        let document = root.appending(path: "session.sqlite")
        try Data("keep".utf8).write(to: document)
        let store = AdvancedStorage(home: s.home, now: { Date().addingTimeInterval(40 * 86400) })
        func scan() throws -> [AdvancedStorage.AppGroup] {
            try store.scan(includeManaged: false) { _ in false }.applications
        }
        let group = try XCTUnwrap(scan().first)
        XCTAssertTrue(group.verified)
        XCTAssertEqual(group.urls, [cache])
        let item = try XCTUnwrap(group.entries.first?.selection)
        XCTAssertTrue(try store.scan(includeManaged: false) { _ in true }.applications.isEmpty)
        let receipt = store.clean([item], ignoring: .init(), isRunning: { _ in false },
                                  moveFile: { _ in XCTFail(); return nil }, moveFolder: s.move)
        XCTAssertNil(receipt.first?.failure)
        let saved = try XCTUnwrap(receipt.first?.recovery)
        let live = AdvancedStorage(home: s.home)
        _ = try graphicsCache(root)
        let records = [ActivityRecord(.trash, title: "Test", receipt: saved)]
        let observations = try live.cacheHistory(records, ignoring: .init(), isRunning: { _ in false })
        XCTAssertGreaterThan(try XCTUnwrap(observations.first?.reappeared), 0)
        XCTAssertTrue(try live.scan(includeManaged: false, records: records) { _ in false }.applications.isEmpty)
        try fm.removeItem(at: cache)
        try saved.checkAndRestore(move: true, isRunning: { _ in false })
        let restored = records + [ActivityRecord(.restore, title: "Test", receipt: saved)]
        let history = try live.cacheHistory(restored, ignoring: .init(), isRunning: { _ in false })
        XCTAssertTrue(try XCTUnwrap(history.first).restored)
        XCTAssertNil(history.first?.reappeared)
        XCTAssertEqual(try Data(contentsOf: document), Data("keep".utf8))
        let current = try XCTUnwrap(scan().first?.entries.first?.selection)
        try Data("changed".utf8).write(to: s.review.url.appending(path: "Contents/Info.plist"))
        XCTAssertTrue(try scan().isEmpty)
        XCTAssertNotNil(store.clean([current], ignoring: .init(), isRunning: { _ in false },
            moveFile: { _ in XCTFail(); return nil }, moveFolder: { _ in XCTFail(); return nil }).first?.failure)
    }

    func testManagerOnlyNamesRequireRecoveryAndStayOutOfOtherTools() throws {
        let cases = [("Signal", "org.whispersystems.signal-desktop"), ("Element", "im.riot.app"),
                     ("Zulip", "org.zulip.zulip-electron"), ("Insomnia", "com.insomnia.app"),
                     ("VSCodium", "com.vscodium"), ("VSCodium - Insiders", "com.vscodium.VSCodiumInsiders"),
                     ("Code - OSS", "com.visualstudio.code.oss")]
        for (name, id) in cases {
            let s = try sample(id: id)
            let root = s.apps.supportFolder(name)
            let cache = try graphicsCache(root)
            let app = try s.apps.prepare(s.review)
            XCTAssertTrue(app.recoveryPaths.contains(cache))
            XCTAssertFalse(s.apps.related(id, includeNamed: false).contains { $0.0 == cache })
            XCTAssertNil(AdvancedStorage(home: s.home).desktopCache(at: cache))
            XCTAssertTrue(CleanupRules.protects(s.cache, home: s.home) { _ in false })
            XCTAssertNil(AppPlan([app], extras: [root]))
            let plan = try XCTUnwrap(AppPlan([app], extras: [cache], reset: true))
            let moves = s.apps.execute(plan, isRunning: { _ in false }, move: s.move)
            XCTAssertEqual(moves.compactMap(\.failure), [])
            let ticket = try XCTUnwrap(moves.first?.recovery)
            try ticket.checkAndRestore(move: true, isRunning: { _ in false })
            XCTAssertTrue(fm.fileExists(atPath: cache.path))
        }
    }

    func testSandboxRecoveryCountsOnlyRecognizedChildrenAndPreservesDocuments() async throws {
        let s = try sample(id: "org.whispersystems.signal-desktop", sandboxed: true)
        let id = s.review.bundleID
        let root = s.home.appending(path: "Library/Containers/\(id)", directoryHint: .isDirectory)
        let library = root.appending(path: "Data/Library")
        let cache = try graphicsCache(library.appending(path: "Application Support/Signal"))
        let other = try graphicsCache(library.appending(path: "Caches/\(id)"))
        let unknown = try graphicsCache(library.appending(path: "Application Support/Other"))
        let group = try graphicsCache(s.home.appending(path: "Library/Group Containers/\(id)/Data/Library/Caches"))
        let document = root.appending(path: "Data/Documents/note.pdf")
        try fm.createDirectory(at: document.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("private".utf8).write(to: document)
        let app = try s.apps.prepare(s.review)
        XCTAssertEqual(app.recoveryPaths, [app.url, s.cache, s.prefs, cache, other])
        XCTAssertEqual(app.footprint, try s.apps.measure(s.review, ignoring: .init()).footprint)
        let container = try XCTUnwrap(app.protectedData.first { $0.url == root })
        XCTAssertEqual(ItemInsight.related(container, app: app, protected: true).recovery, .protected)
        for kept in [root, library, document, unknown, group] {
            XCTAssertNil(AppPlan([app], extras: [kept], reset: true))
        }
        let ignored = IgnoreList(paths: [cache.appending(path: "index").path])
        XCTAssertFalse(try s.apps.prepare(s.review, ignoring: ignored).recoveryPaths.contains(cache))
        let plan = try XCTUnwrap(AppPlan([app], extras: [cache], reset: true))
        XCTAssertTrue(plan.conflicts(with: ignored))
        XCTAssertNotNil(s.apps.execute(plan, isRunning: { $0.hasSuffix(".helper.GPU") }) { _ in
            XCTFail("Running helpers must block sandbox moves")
            return nil
        }.first?.failure)
        let history = await ActivityHistory.load(home: s.home)
        let log = try history.startBatch(source: "Applications", planned: 1)
        let receipts = CleanupJournal.$current.withValue(log) {
            s.apps.execute(plan, isRunning: { _ in false }, move: s.move)
        }
        XCTAssertEqual(receipts.compactMap(\.failure), [])
        let saved = await ActivityHistory.load(home: s.home)
        XCTAssertEqual(saved.interrupted?.review?.outcome, .verified)
        let receipt = try XCTUnwrap(saved.records.first?.recovery)
        XCTAssertNil(TrashRecovery.reopen(receipt.ticket, path: unknown.path, home: s.home))
        XCTAssertNil(TrashRecovery.reopen(receipt.ticket, path: group.path, home: s.home))
        try fm.createDirectory(at: cache, withIntermediateDirectories: false)
        XCTAssertThrowsError(try receipt.checkAndRestore(move: true, isRunning: { _ in false }))
        try fm.removeItem(at: cache)
        try receipt.checkAndRestore(move: true, isRunning: { _ in false })
        XCTAssertEqual(try Data(contentsOf: document), Data("private".utf8))
        XCTAssertTrue(fm.fileExists(atPath: cache.appending(path: "data_0").path))
    }

    func testSandboxRequiresMatchingSealedEntitlementAndPrivateLayout() throws {
        let samples = try [sample(), sample(sandboxed: true, signingID: "org.other.app"), sample(sandboxed: true)]
        for (index, s) in samples.enumerated() {
            let root = s.home.appending(path: "Library/Containers/\(s.review.bundleID)/Data/Library/Caches")
            let cache = try graphicsCache(root)
            let app = try s.apps.prepare(s.review)
            if index < 2 {
                XCTAssertNil(s.review.recoveryOwner?.sandboxed)
                XCTAssertFalse(app.extras.contains { $0.url == cache })
                XCTAssertNil(app.recoveryOwner?.destination(cache.path, home: s.home))
                continue
            }
            XCTAssertTrue(app.recoveryPaths.contains(cache))
            for name in ["account.keychain-db", "notes.pdf", "local.sqlite"] {
                let file = cache.appending(path: name)
                let direct = s.cache.appending(path: name)
                for url in [file, direct] { try Data("private".utf8).write(to: url) }
                let fresh = try s.apps.prepare(s.review)
                XCTAssertFalse(fresh.extras.contains { $0.url == cache || $0.url == s.cache })
                for url in [file, direct] { try fm.removeItem(at: url) }
            }
            try fm.createSymbolicLink(at: cache.appending(path: "f_123456"), withDestinationURL: s.prefs)
            XCTAssertFalse(try s.apps.prepare(s.review).recoveryPaths.contains(cache))
        }
    }

    func testLinkedTrashBlocksNewCacheAtReviewAndMove() throws {
        let s = try sample(id: "com.insomnia.app")
        let cache = try graphicsCache(s.apps.supportFolder("Insomnia"))
        let app = try s.apps.prepare(s.review)
        let plan = try XCTUnwrap(AppPlan([app], extras: [cache], reset: true))
        let bin = s.home.appending(path: ".Trash")
        let old = s.home.appending(path: "Moved")
        try fm.moveItem(at: bin, to: old)
        try fm.createSymbolicLink(at: bin, withDestinationURL: old)
        XCTAssertFalse(try s.apps.prepare(s.review).extras.contains { $0.url == cache })
        XCTAssertNotNil(s.apps.execute(plan, isRunning: { _ in false }) { _ in
            XCTFail("A linked Trash cannot receive a new recoverable cache")
            return nil
        }.first?.failure)
    }

    func testReplacingContainerInvalidatesReviewRetryAndPutBack() throws {
        let s = try sample(sandboxed: true)
        let container = s.home.appending(path: "Library/Containers/\(s.review.bundleID)", directoryHint: .isDirectory)
        let cache = try graphicsCache(container.appending(path: "Data/Library/Caches"))
        func replaceContainer() throws {
            let old = s.home.appending(component: UUID().uuidString)
            try fm.moveItem(at: container, to: old)
            try fm.createDirectory(at: container, withIntermediateDirectories: false)
            try fm.moveItem(at: old.appending(path: "Data"), to: container.appending(path: "Data"))
        }
        func plan() throws -> AppPlan {
            try XCTUnwrap(AppPlan([s.apps.prepare(s.review)], extras: [cache], reset: true))
        }
        let reviewed = try plan()
        let held = ActivityRecord.tool(.held(try XCTUnwrap(reviewed.items.first), .inUse))
        let retry = try XCTUnwrap(CleanupRetry.apps(reviewed, results: [held]).first)
        try replaceContainer()
        XCTAssertNil(try retry.review(ignoring: .init(), history: nil, applications: s.apps,
                                      isRunning: { _ in false }, isKnown: { _ in false }))
        XCTAssertNotNil(s.apps.execute(reviewed, isRunning: { _ in false }) { _ in
            XCTFail("Replaced container must require a new review")
            return nil
        }.first?.failure)
        let receipts = s.apps.execute(try plan(), isRunning: { _ in false }, move: s.move)
        let receipt = try XCTUnwrap(receipts.first?.recovery)
        try replaceContainer()
        XCTAssertThrowsError(try receipt.checkAndRestore(move: true, isRunning: { _ in false }))
        XCTAssertTrue(fm.fileExists(atPath: receipt.trashed.path))
    }

    func testUninstallPauseAfterBundleResumesOnlyVerifiedRelatedFiles() async throws {
        let s = try sample()
        let plan = try XCTUnwrap(AppPlan([s.review], extras: [s.prefs, s.cache]))
        let selection = try BulkCleanup(groups: CleanupRetry.apps(plan, results: nil), planned: plan.items.count)
        let history = await ActivityHistory.load(home: s.home)
        let journal = try history.startBatch(source: "Applications", planned: selection.planned, bulk: selection)
        let pause = ToolBatch(shouldStop: { journal.count == 1 }, record: { journal.record(.tool($0)) })
        let results = CleanupJournal.$current.withValue(journal) {
            s.apps.execute(plan, isRunning: { _ in false }, batch: pause, move: s.move)
        }
        XCTAssertEqual(results.map(\.item.url), [s.review.url])
        XCTAssertNotNil(results.first?.recovery)
        _ = await history.adding(results.map(ActivityRecord.tool), completing: journal)
        let reopened = await ActivityHistory.load(home: s.home)
        XCTAssertEqual(reopened.remaining.first?.completed, 1)
        let group = try XCTUnwrap(reopened.remaining.first?.groups.first)
        XCTAssertEqual(Set(group.items.map(\.url)), [s.prefs, s.cache])
        XCTAssertFalse(reopened.containsRemaining(selection.groups[0]))
        func review() throws -> CleanupRetry.Review? {
            try group.review(ignoring: .init(), history: reopened, applications: s.apps,
                             isRunning: { _ in false }, isKnown: { _ in false })
        }
        guard case .app(let complete) = try review() else { return XCTFail("Expected related file review") }
        XCTAssertTrue(complete.isLeftovers)
        XCTAssertEqual(complete.items.count, 2)
        try Data("new preference".utf8).write(to: s.prefs, options: .atomic)
        guard case .app(let reduced) = try review() else { return XCTFail("Expected untouched cache only") }
        XCTAssertEqual(reduced.items.map(\.url), [s.cache])
        let resume = try reopened.startBatch(source: "Activity", planned: 1, resuming: group)
        let batch = ToolBatch(record: { resume.record(.tool($0)) })
        let finished = CleanupJournal.$current.withValue(resume) {
            s.apps.execute(reduced, isRunning: { _ in false }, batch: batch, move: s.move)
        }
        XCTAssertEqual(finished.compactMap(\.failure), [])
        let final = await reopened.adding(finished.map(ActivityRecord.tool), completing: resume)
        XCTAssertEqual(final.remaining.first?.completed, 2)
        XCTAssertEqual(final.remaining.first?.groups.first?.items.map(\.url), [s.prefs])
        XCTAssertEqual(try Data(contentsOf: s.prefs), Data("new preference".utf8))
        XCTAssertEqual(final.records.compactMap(\.recovery).count, 2)
    }

    func testInterruptedFinderOnlyUninstallNeverRequeuesBundleOrItsData() async throws {
        let s = try sample(signed: false)
        let plan = try XCTUnwrap(AppPlan([s.review], extras: [s.prefs]))
        let selection = try BulkCleanup(groups: CleanupRetry.apps(plan, results: nil), planned: plan.items.count)
        let history = await ActivityHistory.load(home: s.home)
        let journal = try history.startBatch(source: "Applications", planned: selection.planned, bulk: selection)
        // Simulate losing the process after the move but before recording its receipt.
        let bundleOnly = try XCTUnwrap(AppPlan([s.review], extras: []))
        let results = CleanupJournal.$current.withValue(journal) {
            s.apps.execute(bundleOnly, isRunning: { _ in false }, move: s.move)
        }
        XCTAssertEqual(results.compactMap(\.failure), [])
        XCTAssertNil(results.first?.recovery)
        let reopened = await ActivityHistory.load(home: s.home)
        XCTAssertEqual(reopened.interrupted?.review?.outcome, .uncertain)
        XCTAssertTrue(reopened.remaining.isEmpty)
        XCTAssertTrue(reopened.records.isEmpty)
        XCTAssertEqual(try Data(contentsOf: s.prefs), Data("private setting".utf8))
    }

    func testRetryRelatedItemsRequiresOriginalBundleAndNeverRepeatsUninstall() throws {
        let s = try sample(signed: false)
        let item = try XCTUnwrap(s.review.extras.first { $0.url == s.prefs })
        let results = [ActivityRecord.tool(.held(item, .timedOut))]
        func retry(reset: Bool) throws -> CleanupRetry {
            let plan = try XCTUnwrap(AppPlan([s.review], extras: [s.prefs, s.cache], reset: reset))
            return try XCTUnwrap(CleanupRetry.apps(plan, results: results).first)
        }
        func review(_ group: CleanupRetry) throws -> AppPlan? {
            let result = try group.review(ignoring: .init(), history: nil, applications: s.apps,
                                          isRunning: { _ in false }, isKnown: { _ in false })
            guard case .app(let plan) = result else { return nil }
            return plan
        }
        let reset = try retry(reset: true)
        let related = try retry(reset: false)
        let data = try XCTUnwrap(review(reset))
        XCTAssertTrue(data.isReset)
        XCTAssertEqual(data.items, [item])
        XCTAssertNil(try review(related))
        let trash = try XCTUnwrap(s.move(s.review.url))
        XCTAssertNil(try review(reset))
        let leftovers = try XCTUnwrap(review(related))
        XCTAssertTrue(leftovers.isLeftovers)
        XCTAssertEqual(leftovers.items, [item])
        try fm.copyItem(at: trash, to: s.review.url)
        XCTAssertNil(try review(related))
        XCTAssertNil(try review(reset))
        XCTAssertEqual(try Data(contentsOf: s.prefs), Data("private setting".utf8))
    }

    func testOpenBundleAndRelaunchedRetryRecheckSignerAndSelection() async throws {
        let s = try sample()
        let plan = try XCTUnwrap(AppPlan([s.review], extras: [s.prefs]))
        let executable = s.review.url.appending(path: "Contents/MacOS/Example")
        let handle = try FileHandle(forReadingFrom: executable)
        defer { try? handle.close() }
        let results = s.apps.execute(plan, isRunning: { _ in false }) { _ in
            XCTFail("A file held open in the bundle must block the uninstall and its data")
            return nil
        }.map(ActivityRecord.tool)
        XCTAssertEqual(results.first?.fileUseFailure, .inUse)
        try handle.close()
        let original = await ActivityHistory.load(home: s.home)
        _ = await original.adding(results, retries: CleanupRetry.apps(plan, results: results))
        let history = await ActivityHistory.load(home: s.home)
        let group = try XCTUnwrap(history.cleanupRetries.first)
        func review() throws -> CleanupRetry.Review? {
            try group.review(ignoring: .init(), history: history, applications: s.apps,
                             isRunning: { _ in false }, isKnown: { _ in false })
        }
        guard case .app(let newPlan) = try review() else { return XCTFail("Missing retry review") }
        XCTAssertEqual(newPlan.items.map(\.url), [s.review.url])
        try Data("changed".utf8).write(to: executable)
        XCTAssertNil(try review())
        XCTAssertEqual(try Data(contentsOf: s.prefs), Data("private setting".utf8))
    }

    func testNamedCacheAcrossInventoryUninstallAndRecovery() async throws {
        let s = try sample(id: "com.figma.Desktop")
        let named = s.apps.supportFolder("Figma")
        let direct = s.apps.supportFolder(s.review.bundleID)
        let cache = named.appending(path: "Code Cache/js", directoryHint: .isDirectory)
        let gpu = direct.appending(path: "GPUCache", directoryHint: .isDirectory)
        let design = named.appending(path: "Documents/unique.fig")
        let logs = s.home.appending(path: "Library/Logs/com.figma.Desktop", directoryHint: .isDirectory)
        for file in [cache.appending(path: "index"), cache.appending(path: "index-dir/the-real-index"),
                     gpu.appending(path: "index"), gpu.appending(path: "data_0"), design, logs.appending(path: "old.log")] {
            try fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(repeating: 7, count: 8192).write(to: file)
        }
        let app = try s.apps.prepare(s.review)
        let expected = try [app.url, named, direct, s.cache, s.prefs, logs].map { try XCTUnwrap(ToolItem.allocatedSize($0)) }.reduce(0, +)
        XCTAssertEqual(app.footprint, expected)
        XCTAssertEqual(try s.apps.measure(s.review, ignoring: .init()).footprint, expected)
        XCTAssertEqual(app.storageBreakdown.map(\.name), ["App", "Caches", "Logs", "Preferences", "Protected"])
        XCTAssertEqual(CleanupOutcome.total(app.storageBreakdown.map(\.bytes)), expected)
        XCTAssertTrue(app.recoveryPaths.isSuperset(of: [cache, gpu]))
        XCTAssertNil(AppPlan([app], extras: [named]))
        XCTAssertNil(AppPlan([app], extras: [design]))
        let ignore = IgnoreList(paths: [cache.appending(path: "index").path])
        XCTAssertFalse(try s.apps.prepare(s.review, ignoring: ignore).recoveryPaths.contains(cache))
        let reset = try XCTUnwrap(AppPlan([app], extras: [cache], reset: true))
        XCTAssertNotNil(s.apps.execute(reset, isRunning: { $0.hasSuffix(".helper.GPU") }) { _ in
            XCTFail("An active helper blocks reset")
            return nil
        }.first?.failure)
        let moves = s.apps.execute(app, extras: [cache], isRunning: { _ in false }, move: s.move)
        XCTAssertEqual(moves.compactMap(\.failure), [])
        let history = await ActivityHistory.load(home: s.home)
        _ = await history.adding(moves.map(ActivityRecord.tool))
        let saved = await ActivityHistory.load(home: s.home)
        let ready = saved.records.compactMap(\.recovery)
        XCTAssertEqual(ready.count, 2)
        let data = try XCTUnwrap(ready.first { $0.original == cache })
        XCTAssertNil(TrashRecovery.reopen(data.ticket, path: s.apps.supportFolder("Slack").appending(path: "Code Cache/js").path, home: s.home))
        XCTAssertThrowsError(try data.checkAndRestore(move: true, isRunning: { _ in false }))
        try XCTUnwrap(ready.first(where: \.isAppBundle)).checkAndRestore(move: true, isRunning: { _ in false })
        XCTAssertThrowsError(try data.checkAndRestore(move: true, isRunning: { $0.hasSuffix(".helper") }))
        try data.checkAndRestore(move: true, isRunning: { _ in false })
        XCTAssertTrue(fm.fileExists(atPath: cache.appending(path: "index").path))
        XCTAssertTrue(fm.fileExists(atPath: design.path))
        XCTAssertTrue(fm.fileExists(atPath: gpu.path))
    }

    func testNamedCacheNeedsSignedOwnerUniqueInstallationAndRecognizedContents() throws {
        for signed in [false, true] {
            let s = try sample(signed: signed, id: "notion.id")
            let root = s.apps.supportFolder("Notion")
            let cache = root.appending(path: "GPUCache", directoryHint: .isDirectory)
            try fm.createDirectory(at: cache, withIntermediateDirectories: true)
            for name in ["index", "data_0"] { try Data("cache".utf8).write(to: cache.appending(path: name)) }
            let app = try s.apps.prepare(s.review)
            XCTAssertEqual(app.extras.map(\.url), signed ? [cache] : [])
            XCTAssertTrue(app.protectedData.contains { $0.url == root })
            guard signed else { continue }
            let plan = try XCTUnwrap(AppPlan([app], extras: [cache], reset: true))
            let copy = s.home.appending(path: "Applications/Copy.app")
            try fm.copyItem(at: app.url, to: copy)
            XCTAssertTrue(try s.apps.prepare(s.review).extras.isEmpty)
            XCTAssertNotNil(s.apps.execute(plan, isRunning: { _ in false }) { _ in
                XCTFail("A shared copy must protect the cache")
                return nil
            }.first?.failure)
            try fm.removeItem(at: copy)
            try Data("private".utf8).write(to: cache.appending(path: "notes.md"))
            XCTAssertTrue(try s.apps.prepare(s.review).extras.isEmpty)
        }
    }

    func testChangedSignedAppInTrashStopsRelatedPreferenceMove() throws {
        // A replaced executable invalidates Finder evidence immediately. A changed seal
        // still passes that identity check and must be caught by the recovery check.
        for file in ["MacOS/Example", "_CodeSignature/CodeResources"] {
            let s = try sample()
            let target = try XCTUnwrap(s.move(s.review.url))
            let removal = try XCTUnwrap(s.apps.removals(since: [s.review], current: [], ignoring: .init()).first)
            let review = try s.apps.prepare(removal, ignoring: .init())
            XCTAssertTrue(review.recoveryPaths.contains(s.prefs))
            let plan = try XCTUnwrap(AppPlan([review], extras: [s.prefs]))
            try Data("changed".utf8).write(to: target.appending(path: "Contents/" + file))
            XCTAssertEqual(removal.isCurrent(in: s.apps), file == "_CodeSignature/CodeResources")
            let receipts = s.apps.execute(plan, isRunning: { _ in false }) { _ in
                XCTFail("Changed app must leave the preference in place")
                return nil
            }
            XCTAssertNotNil(receipts.first?.failure)
            XCTAssertEqual(try Data(contentsOf: s.prefs), Data("private setting".utf8))
        }
    }

    func testPendingAppAndDependentDataUseTheSameVerifiedRecoverySession() async throws {
        for includeData in [false, true] {
            let s = try sample()
            let history = await ActivityHistory.load(home: s.home)
            let log = try history.startBatch(source: "Applications", planned: 2)
            let bundle = s.review.url
            let batch = ToolBatch(record: { receipt in
                if includeData && receipt.item.url == bundle { log.record(.tool(receipt)) }
            })
            let results = CleanupJournal.$current.withValue(log) {
                s.apps.execute(s.review, extras: includeData ? [s.prefs] : [], isRunning: { _ in false },
                               batch: batch, move: s.move)
            }
            XCTAssertEqual(results.compactMap(\.failure), [])
            let reopened = await ActivityHistory.load(home: s.home)
            XCTAssertEqual(reopened.interrupted?.review?.outcome, .verified)
            XCTAssertEqual(reopened.interrupted?.recorded, results.count)
            let session = try XCTUnwrap(RecoverySession.review(reopened, cleanupID: nil, ignoring: .init()).first)
            XCTAssertEqual(session.items.compactMap(\.ready).count, results.count)
            XCTAssertEqual(session.items.compactMap(\.requiresBundle).count, includeData ? 1 : 0)
            XCTAssertFalse(fm.fileExists(atPath: s.review.url.path))
        }
    }

    func testRecoverAppBeforeItsDataAcrossRelaunch() async throws {
        let s = try sample()
        XCTAssertEqual(s.review.recoveryPaths, [s.review.url, s.prefs, s.cache])
        let receipts = try s.remove()
        let initial = await ActivityHistory.load(home: s.home)
        let batch = try initial.startBatch(source: "Applications", planned: receipts.count)
        for result in receipts { batch.record(.tool(result)) }
        let history = await ActivityHistory.load(home: s.home)
        XCTAssertNil(history.warning)
        XCTAssertEqual(history.interrupted?.recorded, 3)
        let session = try XCTUnwrap(RecoverySession.review(history, cleanupID: nil, ignoring: .init()).first)
        let trash = TrashInventory(home: s.home, mounts: [])
        let full = try trash.scan(history: history)
        let scoped = try trash.scan(cleanupID: XCTUnwrap(session.id), history: history)
        for report in [full, scoped] {
            let items = report.bins.flatMap(\.items)
            XCTAssertEqual(items.count, 3)
            XCTAssertFalse(items.contains(where: \.canDelete))
        }
        let ready = session.items.compactMap(\.ready)
        XCTAssertEqual(ready.count, 3, "\(session.items.compactMap(\.unavailable))")
        let app = try XCTUnwrap(ready.first(where: \.isAppBundle))
        XCTAssertEqual(session.items.compactMap(\.requiresBundle), [app.id, app.id])
        XCTAssertEqual(app.trashed.lastPathComponent, "Example 2.app")
        XCTAssertThrowsError(try ready.first { !$0.isAppBundle }?.restore())
        let restored = TrashRecovery.restore(ready, ignoring: .init())
        XCTAssertEqual(restored.compactMap(\.failure), [])
        XCTAssertEqual(restored.compactMap(\.restoredID).first, app.id)
        XCTAssertEqual(try Data(contentsOf: s.prefs), Data("private setting".utf8))
        XCTAssertEqual(try Data(contentsOf: s.cache.appending(path: "data")), Data("cache".utf8))
        XCTAssertEqual(s.apps.inspect(s.review.url)?.bundleID, s.review.bundleID)
        let saved = await history.adding(restored)
        XCTAssertTrue(try RecoverySession.review(saved, cleanupID: nil, ignoring: .init()).isEmpty)
    }

    func testSignedFrameworkRestoresWithoutAllowingLinksInGenericRecovery() async throws {
        let s = try sample(framework: true)
        XCTAssertNil(s.review.bundle?.recoveryTree)
        XCTAssertNil(s.review.recoveryIssue)
        let receipts = s.apps.execute(s.review, extras: [], isRunning: { _ in false }, move: s.move)
        let initial = await ActivityHistory.load(home: s.home)
        let history = await initial.adding(receipts.map(ActivityRecord.tool))
        let row = try XCTUnwrap(history.records.first)
        let report = try TrashInventory(home: s.home, mounts: []).scan(cleanupID: XCTUnwrap(row.cleanupID), history: history)
        XCTAssertEqual(report.bins.first?.items.count, 1)
        let receipt = try XCTUnwrap(row.recovery)
        XCTAssertNil(receipt.unavailableReason(ignoring: .init()))
        try receipt.restore()
        XCTAssertEqual(try fm.destinationOfSymbolicLink(atPath: receipt.original.path + "/Contents/Frameworks/Beacon.framework/Versions/Current"), "A")
        XCTAssertNil(try ToolItem.capture(receipt.original, label: "")?.recoveryTree)
    }

    func testChangedFrameworkAliasesAndCyclesStayInTrash() throws {
        let s = try sample(framework: true)
        let moves = s.apps.execute(s.review, extras: [], isRunning: { _ in false }, move: s.move)
        let receipt = try XCTUnwrap(moves.first?.recovery)
        let link = receipt.trashed.path + "/Contents/Frameworks/Beacon.framework/Versions/Current"
        for target in ["Current", "../Versions/A", s.home.path, "Missing"] {
            try fm.removeItem(atPath: link)
            try fm.createSymbolicLink(atPath: link, withDestinationPath: target)
            XCTAssertNil(try ToolItem.appSnapshot(receipt.trashed))
        }
        try fm.removeItem(atPath: link)
        try fm.createSymbolicLink(atPath: link, withDestinationPath: "A")
        XCTAssertThrowsError(try receipt.restore())
        XCTAssertFalse(fm.fileExists(atPath: receipt.original.path))
    }

    func testNestedCachesRequireOriginalSupportAndRecognizedLayout() async throws {
        let s = try sample()
        let support = s.home.appending(path: "Library/Application Support/org.example.Fixture", directoryHint: .isDirectory)
        let gpu = support.appending(path: "GPUCache", directoryHint: .isDirectory)
        let code = support.appending(path: "Code Cache/js", directoryHint: .isDirectory)
        for file in [gpu.appending(path: "index"), gpu.appending(path: "data_0"), code.appending(path: "index"),
                     code.appending(path: "index-dir/the-real-index")] {
            try fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("fixture".utf8).write(to: file)
        }
        let app = try s.apps.prepare(s.review)
        XCTAssertTrue(app.recoveryPaths.isSuperset(of: [gpu, code]))
        let plan = try XCTUnwrap(AppPlan([app], extras: [gpu, code], reset: true))
        let results = s.apps.execute(plan, isRunning: { _ in false }, move: s.move)
        let initial = await ActivityHistory.load(home: s.home)
        _ = await initial.adding(results.map(ActivityRecord.tool))
        let history = await ActivityHistory.load(home: s.home)
        let restored = try history.recoverable(cleanupID: nil, ignoring: .init()).compactMap(\.recovery)
        let graphics = try XCTUnwrap(restored.first { $0.original == gpu })
        let javascript = try XCTUnwrap(restored.first { $0.original == code })
        try graphics.restore()
        XCTAssertTrue(fm.fileExists(atPath: gpu.appending(path: "index").path))
        let git = support.appending(path: ".git")
        try fm.createDirectory(at: git, withIntermediateDirectories: false)
        XCTAssertFalse(javascript.canRestore)
        try fm.removeItem(at: git)
        XCTAssertTrue(javascript.canRestore)
        let old = s.home.appending(path: "Old")
        try fm.moveItem(at: support, to: old)
        try fm.createDirectory(at: support, withIntermediateDirectories: false)
        try fm.moveItem(at: old.appending(path: "Code Cache"), to: code.deletingLastPathComponent())
        XCTAssertThrowsError(try javascript.restore())
        XCTAssertTrue(fm.fileExists(atPath: javascript.trashed.path))
    }

    func testNestedCacheMoveRechecksReviewedSupportAndLateChanges() throws {
        let s = try sample()
        let support = s.apps.supportFolder(s.review.bundleID)
        let code = support.appending(path: "Code Cache/js", directoryHint: .isDirectory)
        try fm.createDirectory(at: code.appending(path: "index-dir"), withIntermediateDirectories: true)
        try Data("index".utf8).write(to: code.appending(path: "index"))
        try Data("fixture".utf8).write(to: code.appending(path: "index-dir/the-real-index"))
        let app = try s.apps.prepare(s.review)
        let plan = try XCTUnwrap(AppPlan([app], extras: [code], reset: true))
        let item = try XCTUnwrap(plan.items.first)
        let old = s.home.appending(path: "Old")
        try fm.moveItem(at: support, to: old)
        try fm.createDirectory(at: support, withIntermediateDirectories: false)
        try fm.moveItem(at: old.appending(path: "Code Cache"), to: code.deletingLastPathComponent())
        XCTAssertTrue(item.isCurrent())
        let results = s.apps.execute(plan, isRunning: { _ in false }) { _ in
            XCTFail("A replacement support folder must require a fresh review")
            return nil
        }
        XCTAssertNotNil(results.first?.failure)

        let fresh = try s.apps.prepare(s.review)
        var checked = false
        XCTAssertThrowsError(try TrashRecovery.recordAppItem(item, app: fresh, home: s.home, validateApp: {
            checked = true
            do {
                try self.fm.moveItem(at: code, to: old.appending(path: "original-js"))
                try self.fm.createDirectory(at: code, withIntermediateDirectories: false)
            } catch { XCTFail(error.localizedDescription) }
            return true
        }) { _ in
            XCTFail("A replaced cache must stay in place")
            return nil
        })
        XCTAssertTrue(checked)
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: code.path), [])
    }

    func testResetRejectsNewSettingsChangedCacheAndIgnoredOwner() throws {
        let s = try sample()
        let items = try s.remove(reset: true).compactMap(\.recovery)
        let prefs = try XCTUnwrap(items.first { $0.original == s.prefs })
        let cache = try XCTUnwrap(items.first { $0.original == s.cache })
        XCTAssertThrowsError(try prefs.checkAndRestore(move: true, isRunning: { _ in true }))
        XCTAssertTrue(prefs.isIgnored(by: .init(paths: [s.review.url.path])))
        try Data("regenerated".utf8).write(to: s.prefs)
        try Data("modified".utf8).write(to: cache.trashed.appending(path: "data"))
        XCTAssertEqual(TrashRecovery.restore(items, ignoring: .init()).filter(\.failed).count, 2)
        XCTAssertEqual(try Data(contentsOf: s.prefs), Data("regenerated".utf8))
        XCTAssertTrue(fm.fileExists(atPath: prefs.trashed.path))
        XCTAssertFalse(fm.fileExists(atPath: s.cache.path))
    }

    func testInterruptedRestoreRechecksOnlyRemainingFilesOnRelaunch() async throws {
        let s = try sample()
        let moves = try s.remove()
        let initial = await ActivityHistory.load(home: s.home)
        let history = await initial.adding(moves.map(ActivityRecord.tool))
        let bundle = try XCTUnwrap(moves.first?.recovery)
        let log = try history.startBatch(source: "Put Back", planned: moves.count)
        let result = try XCTUnwrap(TrashRecovery.restore([bundle], ignoring: .init()).first)
        XCTAssertEqual(result.restoredID, bundle.id)
        log.record(result)
        let reloaded = await ActivityHistory.load(home: s.home)
        XCTAssertEqual(reloaded.interrupted?.recorded, 1)
        let session = try XCTUnwrap(RecoverySession.review(reloaded, cleanupID: nil, ignoring: .init()).first)
        XCTAssertEqual(session.appGroups.count, 1)
        let pending = try XCTUnwrap(session.appGroups.values.first)
        XCTAssertEqual(Set(pending.map(\.original)), [s.cache, s.prefs])
        XCTAssertTrue(session.items.allSatisfy { $0.requiresBundle == nil })
        for item in pending { XCTAssertTrue(fm.fileExists(atPath: item.trashed.path)) }
        try Data("new setting".utf8).write(to: s.prefs)
        let rechecked = try XCTUnwrap(RecoverySession.review(reloaded, cleanupID: nil, ignoring: .init()).first)
        XCTAssertEqual(rechecked.appGroups.values.first?.map(\.original), [s.cache])
    }

    func testPartialRestoreLeavesRecreatedCacheAndCanResumePreferences() throws {
        let s = try sample()
        let items = try s.remove().compactMap(\.recovery)
        try fm.createDirectory(at: s.cache, withIntermediateDirectories: false)
        XCTAssertEqual(TrashRecovery.restore(items, ignoring: .init()).map(\.failed), [false, true, false])
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: s.cache.path), [])
        XCTAssertTrue(fm.fileExists(atPath: s.prefs.path))
    }

    func testReinstallAndAlteredBundleCannotRecover() throws {
        let s = try sample()
        let items = try s.remove().compactMap(\.recovery)
        let app = try XCTUnwrap(items.first(where: \.isAppBundle))
        try fm.copyItem(at: app.trashed, to: app.original)
        XCTAssertTrue(TrashRecovery.restore(items, ignoring: .init()).allSatisfy(\.failed))
        XCTAssertFalse(fm.fileExists(atPath: s.prefs.path))
        try fm.moveItem(at: app.original, to: s.home.appending(path: "Replacement.app"))
        try Data("modified".utf8).write(to: app.trashed.appending(path: "Contents/MacOS/Example"))
        XCTAssertThrowsError(try app.restore())
        XCTAssertFalse(fm.fileExists(atPath: app.original.path))
    }

    func testLastSecondSwapNeverFallsBackToManualMove() throws {
        let s = try sample()
        let prefs = try XCTUnwrap(s.review.extras.first { $0.url == s.prefs })
        try Data("different item".utf8).write(to: s.prefs, options: .atomic)
        XCTAssertThrowsError(try TrashRecovery.recordAppItem(prefs, app: s.review, home: s.home, validateApp: { true }) { _ in
            XCTFail("Changed preference must not move")
            return nil
        })
        XCTAssertEqual(try Data(contentsOf: s.prefs), Data("different item".utf8))
    }

    func testUntrustedPathsMissingTrashAndUnsupportedInstallation() throws {
        let s = try sample()
        let items = try s.remove(reset: true).compactMap(\.recovery)
        let prefs = try XCTUnwrap(items.first { $0.original == s.prefs })
        for path in ["Library/Preferences/org.another.App.plist", "Library/Preferences/../other", "Downloads/File"] {
            XCTAssertNil(TrashRecovery.reopen(prefs.ticket, path: s.home.path + "/" + path, home: s.home))
        }
        try fm.moveItem(at: prefs.trashed, to: s.home.appending(path: "elsewhere"))
        XCTAssertThrowsError(try prefs.restore())
        let other = try sample(signed: false)
        XCTAssertTrue(other.review.recoveryPaths.isEmpty)
        XCTAssertNotNil(other.review.recoveryIssue)
        XCTAssertTrue(try other.remove().compactMap(\.recovery).isEmpty)
    }
}
