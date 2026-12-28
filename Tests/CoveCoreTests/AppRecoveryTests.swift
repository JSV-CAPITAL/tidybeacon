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

    private func sample(signed: Bool = true) throws -> Sample {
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
        XCTAssertThrowsError(try TrashRecovery.recordAppItem(prefs, app: s.review, home: s.home) { _ in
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
        XCTAssertTrue(try other.remove().compactMap(\.recovery).isEmpty)
    }
}
