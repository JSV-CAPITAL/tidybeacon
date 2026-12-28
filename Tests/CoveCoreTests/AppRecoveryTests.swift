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

    private func sample(signed: Bool = true, framework: Bool = false) throws -> Sample {
        let home = try fixture()
        let id = "org.example.Fixture"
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
            sign.arguments = ["--force", "--sign", "-", "--timestamp=none", bundle.path]
            try sign.run()
            sign.waitUntilExit()
            XCTAssertEqual(sign.terminationStatus, 0)
        }
        let apps = Applications(home: home, applications: system)
        let review = try apps.prepare(XCTUnwrap(apps.scan().apps.first))
        return Sample(home: home, apps: apps, review: review, prefs: prefs, cache: cache)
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
