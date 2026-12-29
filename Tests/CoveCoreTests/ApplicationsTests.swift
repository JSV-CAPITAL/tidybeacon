import Foundation
import XCTest
@testable import CoveCore

final class ApplicationsTests: XCTestCase {
    private let fm = FileManager.default
    private let id = "org.example.Sample"

    @discardableResult
    private func write(_ root: URL, _ path: String, _ data: Data = Data("fixture".utf8)) throws -> URL {
        let url = root.appending(path: path, directoryHint: .notDirectory)
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url, options: .atomic)
        return url
    }

    private func install(_ root: URL, name: String = "Sample", identifier: String? = nil) throws -> URL {
        let url = root.appending(path: "\(name).app", directoryHint: .isDirectory)
        let plist = try PropertyListSerialization.data(fromPropertyList: [
            "CFBundlePackageType": "APPL", "CFBundleIdentifier": identifier ?? id,
            "CFBundleShortVersionString": "2.0", "CFBundleExecutable": "Sample"
        ], format: .binary, options: 0)
        try write(url, "Contents/Info.plist", plist)
        let binary = try write(url, "Contents/MacOS/Sample")
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: binary.path)
        return url
    }

    func testProtectedPathsBlockBundleOrOptionalExtra() throws {
        let home = try fixture()
        let apps = Applications(home: home, applications: home)
        let url = try install(home)
        let file = try write(home, "Library/Caches/\(id)/user-file")
        let app = try XCTUnwrap(apps.scan().apps.first)
        XCTAssertEqual(try apps.prepare(app).extras.count, 1)
        var rules = IgnoreList()
        rules.insert(file)
        let review = try apps.prepare(app, ignoring: rules)
        XCTAssertNil(review.blocked)
        XCTAssertTrue(review.extras.isEmpty)
        rules.insert(url.appending(path: "Contents/MacOS/Sample"))
        XCTAssertNotNil(try apps.prepare(app, ignoring: rules).blocked)
    }

    func testVersionComparisonIsNumericAndRejectsAmbiguity() throws {
        XCTAssertEqual(AppVersion("1.2.0.0"), AppVersion("1.2"))
        XCTAssertLessThan(try XCTUnwrap(AppVersion("1.2")), try XCTUnwrap(AppVersion("1.10")))
        for invalid in ["", "v1", "1.2-beta", "1..0", ".1", "1.", "-1", "١", "1.0,2", "1.2.3.4.5.6.7.8.9"] {
            XCTAssertNil(AppVersion(invalid))
        }
    }

    func testCatalogRequiresOneMatchingProductAndBundleIdentifier() throws {
        let root = try fixture()
        let path = try install(root)
        let apps = try Applications(home: root, applications: root).scan().apps
        let record = """
        {"token":"sample","tap":"homebrew/cask","disabled":false,"deprecated":false,"version":"2.1,100",
         "artifacts":[{"app":["Sample.app"]},{"zap":[{"trash":["~/Library/Preferences/\(id).plist"]}]}]}
        """
        func match(_ value: String) throws -> CatalogMatch {
            try XCTUnwrap(AppCatalog.match(apps, data: Data("[\(value)]".utf8)).first)
        }
        let update = try match(record)
        XCTAssertEqual(update.status, .newer)
        XCTAssertEqual(update.latest, "2.1")
        XCTAssertEqual(update.releaseURL?.absoluteString, "https://formulae.brew.sh/cask/sample")
        XCTAssertNil(update.publisherURL)
        XCTAssertEqual(try match(record.replacingOccurrences(of: "2.1", with: "2.0")).status, .noNewer)
        XCTAssertEqual(try match(record + "," + record).status, .unknown)
        for (key, value) in [(id, id + ".beta"), ("Sample.app", "Renamed.app"), ("sample", "../other"),
                             ("2.1", "latest"), ("homebrew/cask", "another/tap"), ("false", "true")] {
            let unmatched = try match(record.replacingOccurrences(of: key, with: value))
            XCTAssertEqual(unmatched.status, .unknown)
            XCTAssertNil(unmatched.releaseURL)
        }
        try write(path, "Contents/_MASReceipt/receipt")
        XCTAssertEqual(try match(record).status, .appStore)
        XCTAssertThrowsError(try AppCatalog.match(apps, data: Data("{}".utf8)))
    }

    @MainActor func testCatalogFailurePreservesInventoryAndCancellationStopsCheck() async throws {
        let root = try fixture()
        let installed = try install(root)
        let apps = Applications(home: root, applications: root)
        let offline = AppCatalog { throw URLError(.notConnectedToInternet) }
        let report = try await UpdateCheck.run(apps: apps, catalog: offline, brew: nil) { _, _ in }
        XCTAssertEqual(report.rows.count, 1)
        XCTAssertFalse(try XCTUnwrap(report.rows.first).checked)
        XCTAssertEqual(report.warnings.count, 1)
        try write(installed, "Contents/_MASReceipt/receipt")
        let store = try await UpdateCheck.run(apps: apps, catalog: offline, brew: nil) { _, _ in }
        XCTAssertEqual(store.rows.first?.catalog?.status, .appStore)
        let job = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await UpdateCheck.run(apps: apps, catalog: offline, brew: nil) { _, _ in }
        }
        do { _ = try await job.value; XCTFail("Expected cancellation") }
        catch is CancellationError {}
    }

    func testOnlyDirectThirdPartyAppsAndExactRelatedItemsAreOffered() throws {
        let home = try fixture()
        let root = home.appending(path: "Shared", directoryHint: .isDirectory)
        let apps = Applications(home: home, applications: root)
        let app = try install(root)
        _ = try install(root, name: "System", identifier: "com.apple.Finder")
        _ = try install(root, name: "Self", identifier: "org.diskcove.app")
        _ = try install(root, name: "Invalid", identifier: "org.bad/../../Documents")
        _ = try install(root, name: "Nested/Other", identifier: "org.unrelated.App")
        try write(root, "NotABundle.app/note")
        try fm.createSymbolicLink(at: root.appending(path: "Link.app"), withDestinationURL: app)
        let plist = try write(home, "Library/Preferences/\(id).plist")
        let cache = try write(home, "Library/Caches/\(id)/image")
        try write(home, "Library/Caches/\(id)-Other/data")
        try write(home, "Library/Application Support/\(id)/user-data")
        let unrelated = try write(home, "Documents/data")
        try fm.createDirectory(at: home.appending(path: "Library/Logs"), withIntermediateDirectories: true)
        try fm.createSymbolicLink(at: home.appending(path: "Library/Logs/\(id)"),
                                  withDestinationURL: unrelated.deletingLastPathComponent())
        let result = try apps.scan()
        XCTAssertEqual(result.apps.map(\.url), [app])
        // The link and incomplete bundle make it impossible to rule out a shared installation.
        XCTAssertTrue(try apps.prepare(XCTUnwrap(result.apps.first)).extras.isEmpty)
        try fm.removeItem(at: root.appending(path: "Link.app"))
        try fm.removeItem(at: root.appending(path: "NotABundle.app"))
        let review = try apps.prepare(XCTUnwrap(result.apps.first))
        XCTAssertEqual(review.version, "2.0")
        XCTAssertNil(review.blocked)
        XCTAssertNotNil(review.bytes)
        XCTAssertEqual(Set(review.extras.map(\.url)), [cache.deletingLastPathComponent(), plist])
        let invalid = apps.execute(review, extras: [unrelated], isRunning: { _ in false }) { _ in XCTFail(); return nil }
        XCTAssertNotNil(invalid.first?.failure)
        var moved: [URL] = []
        let results = apps.execute(review, extras: [plist], isRunning: { _ in false }) { url in
            try fm.moveItem(at: url, to: home.appending(path: url.lastPathComponent))
            moved.append(url)
            return nil
        }
        XCTAssertEqual(moved, [app, plist])
        XCTAssertTrue(results.compactMap(\.failure).isEmpty)
        XCTAssertTrue(fm.fileExists(atPath: cache.path))
    }

    func testRunningAppUnpreparedAppOrFailedMoveKeepsRelatedItems() throws {
        let home = try fixture()
        let root = home.appending(path: "Shared", directoryHint: .isDirectory)
        let apps = Applications(home: home, applications: root)
        let app = try install(root)
        let prefs = try write(home, "Library/Preferences/\(id).plist")
        let scanned = try XCTUnwrap(apps.scan().apps.first)
        let noPlan = apps.execute(scanned, extras: [], isRunning: { _ in false }) { _ in XCTFail(); return nil }
        XCTAssertNotNil(noPlan.first?.failure)
        let prepared = try apps.prepare(scanned)
        let active = apps.execute(prepared, extras: [prefs], isRunning: { $0 == id }) { _ in XCTFail(); return nil }
        XCTAssertEqual(active.compactMap(\.failure).count, 2)
        let denied = apps.execute(prepared, extras: [prefs], isRunning: { _ in false }) { url in
            XCTAssertEqual(url, app)
            throw CocoaError(.fileWriteNoPermission)
        }
        XCTAssertEqual(denied.compactMap(\.failure).count, 2)
    }

    func testSwappedBundleAndChangedContentsAreRejected() throws {
        let home = try fixture()
        let root = home.appending(path: "Shared", directoryHint: .isDirectory)
        let apps = Applications(home: home, applications: root)
        let bundle = try install(root)
        let selected = try XCTUnwrap(apps.scan().apps.first)
        let prepared = try apps.prepare(selected)
        try write(bundle, "Contents/Resources/new")
        let changed = apps.execute(prepared, extras: [], isRunning: { _ in false }) { _ in XCTFail(); return nil }
        XCTAssertNotNil(changed.first?.failure)
        let relocated = home.appending(path: "Replaced.app")
        try fm.moveItem(at: bundle, to: relocated)
        try fm.createSymbolicLink(at: bundle, withDestinationURL: relocated)
        XCTAssertNotNil(try apps.prepare(selected).blocked)
        let swapped = apps.execute(prepared, extras: [], isRunning: { _ in false }) { _ in XCTFail(); return nil }
        XCTAssertNotNil(swapped.first?.failure)
    }

    func testInaccessibleApplicationRootOrUnreadablePlistSuppressesExtras() throws {
        let home = try fixture()
        let root = home.appending(path: "Shared", directoryHint: .isDirectory)
        let apps = Applications(home: home, applications: root)
        _ = try install(root)
        try write(home, "Library/Preferences/\(id).plist")
        let selected = try XCTUnwrap(apps.scan().apps.first)
        XCTAssertEqual(try apps.prepare(selected).extras.count, 1)
        let other = home.appending(path: "Applications")
        try fm.createSymbolicLink(at: other, withDestinationURL: root)
        XCTAssertTrue(try apps.prepare(selected).extras.isEmpty)
        try fm.removeItem(at: other)
        try write(other, "Broken.app/Contents/Info.plist", Data())
        XCTAssertTrue(try apps.prepare(selected).extras.isEmpty)
    }

    func testSharedIdentifierProtectsPreferencesEvenWhenSecondAppAppearsAfterReview() throws {
        let home = try fixture()
        let root = home.appending(path: "Shared", directoryHint: .isDirectory)
        let apps = Applications(home: home, applications: root)
        let bundle = try install(root)
        let prefs = try write(home, "Library/Preferences/\(id).plist")
        let selected = try XCTUnwrap(apps.scan().apps.first)
        let prepared = try apps.prepare(selected)
        XCTAssertEqual(prepared.extras.map(\.url), [prefs])
        let copy = try install(home.appending(path: "Applications"), name: ".Hidden", identifier: id.lowercased())
        try fm.removeItem(at: copy.appending(path: "Contents/MacOS/Sample"))
        XCTAssertTrue(try apps.prepare(selected).extras.isEmpty)
        let results = apps.execute(prepared, extras: [prefs], isRunning: { _ in false }) { url in
            XCTAssertEqual(url, bundle)
            try fm.moveItem(at: url, to: home.appending(path: "Moved.app"))
            return nil
        }
        XCTAssertEqual(results.map { $0.failure == nil }, [true, false])
        XCTAssertTrue(fm.fileExists(atPath: prefs.path))
    }

    func testFootprintCountsCodeCachesOnceAndKeepsPersonalStorageProtected() throws {
        let home = try fixture()
        let root = home.appending(path: "Shared", directoryHint: .isDirectory)
        let apps = Applications(home: home, applications: root)
        let appURL = try install(root)
        let support = home.appending(path: "Library/Application Support/\(id)", directoryHint: .isDirectory)
        let container = home.appending(path: "Library/Containers/\(id)", directoryHint: .isDirectory)
        try write(support, "GPUCache/index")
        let gpu = try write(support, "GPUCache/data_0").deletingLastPathComponent()
        try write(support, "Code Cache/js/index")
        try write(support, "Code Cache/js/index-dir/the-real-index")
        let code = try write(support, "Code Cache/js/1234567890abcdef_0").deletingLastPathComponent()
        try write(support, "Documents/table")
        try write(container, "Data/Documents/important")
        let app = try XCTUnwrap(apps.scan().apps.first)
        let review = try apps.prepare(app)
        XCTAssertEqual(Set(review.extras.map(\.url)), [gpu, code])
        XCTAssertEqual(Set(review.protectedData.map(\.url)), [support, container])
        let info = ItemInsight.related(try XCTUnwrap(review.protectedData.first), app: review, protected: true)
        XCTAssertEqual(info.advice, .keep)
        XCTAssertEqual(info.recovery, .protected)
        XCTAssertTrue(info.source.contains(review.bundleID))
        XCTAssertEqual(ItemInsight.related(try XCTUnwrap(review.extras.first), app: review, protected: false).recovery, .finder)
        XCTAssertEqual(review.footprint, try [appURL, support, container].map { try XCTUnwrap(ToolItem.allocatedSize($0)) }.reduce(0, +))
        XCTAssertNil(AppPlan([review], extras: [support]))
        XCTAssertNil(AppPlan([review], extras: [container], reset: true))
        let reset = try XCTUnwrap(AppPlan([review], extras: [gpu], reset: true))
        let protected = try write(gpu, "notes.rtf")
        XCTAssertTrue(reset.conflicts(with: IgnoreList(paths: [protected.path])))
        XCTAssertFalse(try apps.prepare(app).extras.contains(where: { $0.url == gpu }))
        let receipts = apps.execute(reset, isRunning: { _ in false }) { _ in XCTFail("Changed cache"); return nil }
        XCTAssertNotNil(receipts.first?.failure)
    }

    func testResetRequiresExplicitChoicesAndRechecksOwnershipAndProcess() throws {
        let home = try fixture()
        let root = home.appending(path: "Shared", directoryHint: .isDirectory)
        let apps = Applications(home: home, applications: root)
        let url = try install(root)
        let log = try write(home, "Library/Logs/\(id)/test").deletingLastPathComponent()
        let cache = try write(home, "Library/Caches/\(id)/file").deletingLastPathComponent()
        let prefs = try write(home, "Library/Preferences/\(id).plist")
        let app = try XCTUnwrap(apps.scan().apps.first)
        let review = try apps.prepare(app)
        XCTAssertNil(AppPlan([review], extras: [], reset: true))
        XCTAssertNil(AppPlan([review], extras: [log], reset: true))
        let reset = try XCTUnwrap(AppPlan([review], extras: [prefs, cache], reset: true))
        XCTAssertEqual(reset.items.map(\.url), [cache, prefs])
        let active = apps.execute(reset, isRunning: { _ in true }) { _ in XCTFail(); return nil }
        XCTAssertEqual(active.compactMap(\.failure).count, 2)
        let receipts = apps.execute(reset, isRunning: { _ in false }) { target in
            XCTAssertEqual(target, cache)
            try self.fm.moveItem(at: target, to: home.appending(path: "moved"))
            _ = try self.install(root, name: "Nested/Other", identifier: self.id.lowercased())
            return nil
        }
        XCTAssertEqual(receipts.map { $0.failure == nil }, [true, false])
        XCTAssertTrue(try apps.prepare(app).sharedData)
        for kept in [log, url, prefs] { XCTAssertTrue(fm.fileExists(atPath: kept.path)) }
    }

    func testUninstallReviewSeparatesReadinessAndLimitsOptionalDataToReadyApps() throws {
        let home = try fixture()
        let root = home.appending(path: "Shared", directoryHint: .isDirectory)
        let apps = Applications(home: home, applications: root)
        let ready = try install(root)
        let running = try install(root, name: "Running", identifier: "org.example.Running")
        let protected = try install(root, name: "Ignored", identifier: "org.example.Ignored")
        let missing = try install(root, name: "Missing", identifier: "org.example.Missing")
        let prefs = try write(home, "Library/Preferences/\(id).plist")
        let kept = try write(home, "Library/Preferences/org.example.Running.plist")
        let selected = try apps.scan().apps
        try fm.moveItem(at: missing, to: home.appending(path: "Moved.app"))
        let ignored = IgnoreList(paths: [protected.path])
        let reviews = try apps.managerReviews(selected, ignoring: ignored)
        let states = Dictionary(uniqueKeysWithValues: reviews.map { app in
            (app.url, app.readiness { $0 == "org.example.Running" })
        })
        XCTAssertEqual(states, [ready: .ready, running: .running, protected: .protected, missing: .unavailable])
        let plan = try XCTUnwrap(AppPlan.ready(reviews, extras: [prefs, kept]) { $0 == "org.example.Running" })
        XCTAssertEqual(plan.apps.map(\.url), [ready])
        XCTAssertEqual(plan.items.map(\.url), [ready, prefs])
        XCTAssertNil(AppPlan.ready(reviews, extras: [prefs, kept]) { _ in true })
        XCTAssertTrue(fm.fileExists(atPath: kept.path))
    }

    func testPublisherUninstallersAndPrivilegedHelpersRequireManualRemoval() throws {
        let home = try fixture()
        let apps = Applications(home: home, applications: home)
        let vendor = try install(home)
        try write(vendor, "Contents/Resources/Uninstall Sample.app/Contents/Info.plist")
        let privileged = try install(home, name: "Privileged", identifier: "org.example.Privileged")
        let url = privileged.appending(path: "Contents/Info.plist")
        var info = try PropertyListDecoder().decode([String: String].self, from: Data(contentsOf: url)) as [String: Any]
        info["SMPrivilegedExecutables"] = ["org.example.Privileged.helper": "fixture"]
        try PropertyListSerialization.data(fromPropertyList: info, format: .binary, options: 0).write(to: url)
        let script = try install(home, name: "Vendor", identifier: "org.example.Vendor")
        try write(script, "Contents/Resources/Uninstall Vendor.command")
        let daemon = try install(home, name: "Daemon", identifier: "org.example.Daemon")
        try write(daemon, "Contents/Library/LaunchDaemons/org.example.Daemon.plist")
        let review = try apps.managerReviews(apps.scan().apps, ignoring: .init())
        XCTAssertEqual(review.count, 4)
        for app in review {
            XCTAssertEqual(app.readiness { _ in true }, .protected)
            XCTAssertNil(AppPlan([app], extras: []))
            XCTAssertTrue(app.extras.isEmpty)
        }
    }

    func testUninstallBatchRetiresBlockedOrForgottenAppAndRevalidatesOtherInstallation() throws {
        let home = try fixture()
        let root = home.appending(path: "Shared", directoryHint: .isDirectory)
        let apps = Applications(home: home, applications: root)
        let first = try install(root, name: "First")
        let second = try install(root, name: "Second", identifier: "org.Second")
        let prefs = try write(home, "Library/Preferences/\(id).plist")
        let reviews = try apps.managerReviews(apps.scan().apps, ignoring: .init())
        let plan = try XCTUnwrap(AppPlan(reviews, extras: [prefs]))
        let bulk = try BulkCleanup(groups: CleanupRetry.apps(plan, results: nil), planned: 3)
        let selection = try XCTUnwrap(bulk.groups.first?.items.first)
        XCTAssertEqual(selection.url, first)
        let forgotten = try XCTUnwrap(bulk.dismissing(selection.id))
        XCTAssertEqual(forgotten.dismissed, 2)
        XCTAssertEqual(forgotten.remaining, 1)
        let failed = ActivityRecord.tool(.held(plan.items[0], .inUse))
        let next = try XCTUnwrap(bulk.advancing([failed], pending: nil))
        XCTAssertEqual(next.blocked, 2)
        XCTAssertEqual(next.remaining, 1)
        let group = try XCTUnwrap(next.groups.first)
        func review(running: Bool = false) throws -> CleanupRetry.Review? {
            try group.review(ignoring: .init(), history: nil, applications: apps,
                             isRunning: { _ in running }, isKnown: { _ in false })
        }
        XCTAssertNil(try review(running: true))
        guard case .app(let approved) = try review() else { return XCTFail("Expected a fresh review") }
        XCTAssertEqual(approved.items.map(\.url), [second])
        try write(second, "Contents/MacOS/Sample", Data("replacement".utf8))
        XCTAssertNil(try review())
        XCTAssertTrue(fm.fileExists(atPath: prefs.path))
    }

    func testBatchSkipsRunningAppAndDoesNotTouchItsExtras() throws {
        let home = try fixture()
        let root = home.appending(path: "Shared", directoryHint: .isDirectory)
        let apps = Applications(home: home, applications: root)
        let a = try install(root, name: "A")
        let b = try install(root, name: "B", identifier: "org.other.B")
        let prefs = try write(home, "Library/Preferences/\(id).plist")
        let reviews = try apps.scan().apps.map { try apps.prepare($0) }
        XCTAssertNil(AppPlan(reviews, extras: [prefs], reset: true))
        XCTAssertNil(AppPlan([reviews[0], reviews[0]], extras: []))
        let batch = try XCTUnwrap(AppPlan(reviews, extras: [prefs]))
        XCTAssertTrue(batch.conflicts(with: IgnoreList(paths: [b.path])))
        XCTAssertEqual(batch.items.map(\.url), [a, prefs, b])
        let receipts = apps.execute(batch, isRunning: { $0 == self.id }) { target in
            XCTAssertEqual(target, b)
            try self.fm.moveItem(at: target, to: home.appending(path: "gone"))
            return nil
        }
        XCTAssertEqual(receipts.map { $0.failure == nil }, [false, false, true])
        XCTAssertTrue(fm.fileExists(atPath: prefs.path))
    }

    func testFinderRemovalRequiresSameBundleInTrashAndRejectsReinstalls() throws {
        let home = try fixture()
        let root = home.appending(path: "Shared", directoryHint: .isDirectory)
        let apps = Applications(home: home, applications: root)
        let trash = home.appending(path: ".Trash", directoryHint: .isDirectory)
        let original = try install(root)
        let prefs = try write(home, "Library/Preferences/\(id).plist")
        let previous = try apps.scan().apps
        var inventory = AppWatchInventory()
        XCTAssertTrue(try inventory.poll(apps, ignoring: .init()).isEmpty)
        _ = try install(trash, name: "Different")
        let outside = home.appending(path: "Moved.app", directoryHint: .isDirectory)
        try fm.moveItem(at: original, to: outside)
        XCTAssertTrue(try apps.removals(since: previous, current: [], ignoring: .init()).isEmpty)
        let destination = trash.appending(path: "Sample 2.app", directoryHint: .isDirectory)
        try fm.moveItem(at: outside, to: destination)
        let ignored = IgnoreList(paths: [original.path])
        XCTAssertTrue(try apps.removals(since: previous, current: [], ignoring: ignored).isEmpty)
        let removal = try XCTUnwrap(inventory.poll(apps, ignoring: .init()).first)
        XCTAssertTrue(try inventory.poll(apps, ignoring: .init()).isEmpty)
        XCTAssertEqual(removal.url.path, destination.path)
        let found = try apps.prepare(removal, ignoring: .init())
        let plan = try XCTUnwrap(AppPlan([found], extras: [prefs]))
        XCTAssertTrue(plan.isLeftovers)
        XCTAssertEqual(plan.items.map(\.url), [prefs])
        try fm.moveItem(at: destination, to: original)
        XCTAssertFalse(removal.isCurrent(in: apps))
        XCTAssertThrowsError(try apps.prepare(removal, ignoring: .init()))
        let receipts = apps.execute(plan, isRunning: { _ in false }) { _ in XCTFail("Reinstalled"); return nil }
        XCTAssertNotNil(receipts.first?.failure)
    }

    func testFinderWatchCatchesUpAfterLaunchAndKeepsSeparateReviewChoices() throws {
        let home = try fixture(), root = home.appending(path: "Shared"), trash = home.appending(path: ".Trash")
        let apps = Applications(home: home, applications: root)
        let a = try install(root), b = try install(root, name: "Second", identifier: "com.second.Utility")
        let now = Date.now
        var watch = AppWatchInventory()
        try watch.poll(apps, ignoring: .init(), now: now)
        let saved = try watch.saved()
        try fm.createDirectory(at: trash, withIntermediateDirectories: false)
        try fm.moveItem(at: a, to: trash.appending(path: "Renamed.app"))
        try fm.moveItem(at: b, to: trash.appending(path: "Second.app"))
        watch = try AppWatchInventory(saved: saved, apps: apps)
        XCTAssertTrue(watch.pending.isEmpty)
        XCTAssertEqual(try watch.poll(apps, ignoring: .init(), now: now + 1).count, 2)
        let first = try XCTUnwrap(watch.pending.first { $0.app.url.path == a.path })
        let other = try XCTUnwrap(watch.pending.first { $0.id != first.id })
        watch.snooze(first, now: now + 2)
        watch.dismiss(other)
        watch = try AppWatchInventory(saved: watch.saved(), apps: apps)
        try watch.poll(apps, ignoring: .init(), now: now + 3)
        XCTAssertTrue(watch.pending.isEmpty)
        XCTAssertEqual(watch.snoozedCount, 1)
        try watch.poll(apps, ignoring: .init(), now: now + 86_403)
        XCTAssertEqual(watch.pending.map(\.id), [first.id])
        watch.snooze(first, now: now + 86_404)
        watch.resumeSnoozed()
        try watch.poll(apps, ignoring: .init(), now: now + 86_405)
        XCTAssertEqual(watch.pending.map(\.id), [first.id])
        try watch.poll(apps, ignoring: .init(), now: now + 7 * 86_400 + 1)
        XCTAssertTrue(watch.pending.isEmpty)
        watch = try AppWatchInventory(saved: saved, apps: apps)
        XCTAssertTrue(try watch.poll(apps, ignoring: .init(), now: now + 7 * 86_400).isEmpty)
        XCTAssertTrue(fm.fileExists(atPath: first.url.path))
    }

    func testFinderWatchRetainsEvidenceAcrossAccessFailureAndRejectsChangedExecutable() throws {
        let home = try fixture(), root = home.appending(path: "Shared"), trash = home.appending(path: ".Trash")
        let apps = Applications(home: home, applications: root)
        let a = try install(root), b = try install(root, name: "Second", identifier: "com.second.Utility")
        let own = try XCTUnwrap(apps.scan().apps.first { $0.bundleID != id })
        var watch = AppWatchInventory()
        try watch.poll(apps, ignoring: .init())
        watch.forgetInstallations([own])
        let unavailable = home.appending(path: "Unavailable")
        try fm.createDirectory(at: unavailable, withIntermediateDirectories: false)
        try fm.moveItem(at: a, to: unavailable.appending(path: "Renamed.app"))
        try fm.moveItem(at: b, to: unavailable.appending(path: "Second.app"))
        try fm.createSymbolicLink(at: trash, withDestinationURL: unavailable)
        XCTAssertThrowsError(try watch.poll(apps, ignoring: .init()))
        watch = try AppWatchInventory(saved: watch.saved(), apps: apps)
        try fm.removeItem(at: trash)
        try fm.moveItem(at: unavailable, to: trash)
        XCTAssertEqual(try watch.poll(apps, ignoring: .init()).map(\.app.bundleID), [id])
        let removal = try XCTUnwrap(watch.pending.first)
        let saved = try watch.saved()
        try watch.poll(apps, ignoring: IgnoreList(paths: [removal.url.path]))
        XCTAssertTrue(watch.pending.isEmpty)
        watch = try AppWatchInventory(saved: saved, apps: apps)
        let binary = try write(removal.url, "Contents/MacOS/Sample", Data("other".utf8))
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: binary.path)
        XCTAssertFalse(removal.isCurrent(in: apps))
        try watch.poll(apps, ignoring: .init())
        XCTAssertTrue(watch.pending.isEmpty)
    }

    func testSavedFinderReviewRejectsWrongRootInvalidDataAndReinstallation() throws {
        let home = try fixture(), root = home.appending(path: "Shared"), trash = home.appending(path: ".Trash")
        let apps = Applications(home: home, applications: root)
        let original = try install(root)
        var watch = AppWatchInventory()
        try watch.poll(apps, ignoring: .init())
        let saved = try watch.saved()
        XCTAssertThrowsError(try AppWatchInventory(saved: saved.dropLast(), apps: apps))
        XCTAssertThrowsError(try AppWatchInventory(saved: Data(count: 1_048_577), apps: apps))
        var object = try XCTUnwrap(PropertyListSerialization.propertyList(from: saved, format: nil) as? [String: Any])
        var entries = try XCTUnwrap(object["installed"] as? [[String: Any]])
        entries[0]["name"] = "../Outside.app"
        object["installed"] = entries
        let altered = try PropertyListSerialization.data(fromPropertyList: object, format: .binary, options: 0)
        XCTAssertThrowsError(try AppWatchInventory(saved: altered, apps: apps))
        try fm.createDirectory(at: trash, withIntermediateDirectories: false)
        try fm.moveItem(at: original, to: trash.appending(path: "Sample.app"))
        try watch.poll(apps, ignoring: .init())
        XCTAssertEqual(watch.pending.count, 1)
        watch = try AppWatchInventory(saved: watch.saved(), apps: apps)
        _ = try install(root, name: "Reinstalled")
        try watch.poll(apps, ignoring: .init())
        XCTAssertTrue(watch.pending.isEmpty)
        try fm.moveItem(at: root, to: home.appending(path: "Elsewhere"))
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        watch = try AppWatchInventory(saved: saved, apps: apps)
        XCTAssertTrue(try watch.poll(apps, ignoring: .init()).isEmpty)
    }

    func testFinderWatchSkipsUnsupportedSiblingsButKeepsOwnershipChecks() throws {
        let home = try fixture(), root = home.appending(path: "Shared"), trash = home.appending(path: ".Trash")
        let apps = Applications(home: home, applications: root)
        let app = try install(root)
        let prefs = try write(home, "Library/Preferences/\(id).plist")
        try fm.createDirectory(at: root.appending(path: "Broken.app"), withIntermediateDirectories: false)
        try fm.createSymbolicLink(at: root.appending(path: "Link.app"), withDestinationURL: app)
        var watch = AppWatchInventory()
        try watch.poll(apps, ignoring: .init())
        XCTAssertEqual(watch.skipped, 2)
        try fm.createDirectory(at: trash, withIntermediateDirectories: false)
        try fm.moveItem(at: app, to: trash.appending(path: "Sample.app"))
        watch = try AppWatchInventory(saved: watch.saved(), apps: apps)
        let found = try XCTUnwrap(watch.poll(apps, ignoring: .init()).first)
        let review = try apps.prepare(found, ignoring: .init())
        XCTAssertTrue(review.sharedData)
        XCTAssertNil(AppPlan([review], extras: [prefs]))
    }
}
