import Foundation
import XCTest
@testable import CoveCore

final class AdvancedStorageTests: XCTestCase {
    private let fm = FileManager.default

    private func refuse<T>(_ url: URL) -> T? {
        XCTFail("Unexpected move of \(url.path)")
        return nil
    }

    private let brew = "Library/Caches/Homebrew/downloads/" + String(repeating: "a", count: 64) + "--sample.tar.gz"
    private let partial = "Downloads/Setup.pkg.crdownload"
    private let archive = "Library/Developer/Xcode/Archives/2026-03-02/Release.xcarchive"

    @discardableResult
    private func write(_ home: URL, _ path: String) throws -> URL {
        let url = home.appending(path: path, directoryHint: .notDirectory)
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(repeating: 42, count: 8192).write(to: url)
        return url
    }

    private func storage(_ home: URL, inventory: Data? = nil) -> AdvancedStorage {
        AdvancedStorage(home: home, now: { Date().addingTimeInterval(31 * 86_400) }, simulatorData: { inventory })
    }

    func testRetryOnlyReviewsMatchingFileUseFailuresFromThisSession() throws {
        let home = try fixture()
        let apps = Applications(home: home, applications: home.appending(path: "Apps"))
        for name in ["first", "changed", "ignored", "done", "other"] {
            try write(home, "Downloads/\(name).pkg.crdownload")
        }
        let items = try storage(home).scan(includeManaged: false).entries.compactMap(\.selection)
        func item(_ name: String) throws -> ToolItem {
            try XCTUnwrap(items.first { $0.url.lastPathComponent == "\(name).pkg.crdownload" })
        }
        let first = try item("first")
        let results: [ActivityRecord] = try [
            .tool(.held(first, .timedOut)),
            .tool(.held(item("changed"), .deferred)),
            .tool(.held(item("ignored"), .inUse)),
            .tool(ToolReceipt(item: item("done"), failure: nil)),
            .tool(ToolReceipt(item: item("other"), failure: FileUseFailure.inUse.localizedDescription))
        ]
        XCTAssertEqual(results.first?.fileUseFailure, .timedOut)
        let archive = try JSONEncoder().encode(results)
        let reloaded = try JSONDecoder().decode([ActivityRecord].self, from: archive)
        XCTAssertTrue(CleanupRetry.files(.advanced, items, results: reloaded).isEmpty)
        let group = try XCTUnwrap(CleanupRetry.files(.advanced, items, results: results).first)
        XCTAssertEqual(group.count, 3)
        try Data("changed".utf8).write(to: item("changed").url, options: .atomic)
        let ignored = IgnoreList(paths: [try item("ignored").url.path])
        let review = try group.review(ignoring: ignored, history: nil, applications: apps,
                                      isRunning: { _ in false }, isKnown: { _ in false }, now: storage(home).now)
        guard case .files(.advanced, let fresh) = review else { return XCTFail("Expected a new review") }
        XCTAssertEqual(fresh, [first])
        XCTAssertTrue(items.allSatisfy { fm.fileExists(atPath: $0.url.path) })
        XCTAssertNil(try group.review(ignoring: ignored, history: nil, applications: apps,
                                      isRunning: { _ in false }, isKnown: { _ in false }))
    }

    func testDeepScanAcceptsOnlyGeneratedFilesAndRespectsScope() throws {
        let home = try fixture()
        let store = storage(home)
        let registry = ".cargo/registry/cache/index.crates.io-1949cf8c6b5b557f/"
        let gradle = ".gradle/caches/build-cache-1/"
        let logs = "Library/Logs/DiagnosticReports/"
        let crate = try write(home, registry + "example-1.2.3.crate")
        let cache = try write(home, gradle + String(repeating: "a", count: 32))
        let temp = try write(home, ".gradle/.tmp/gradle-download123456.bin")
        let report = try write(home, logs + "Example-2025-02-18-121314.hang")
        try write(home, logs + "Example-2025-02-18-121314.ips")
        try write(home, logs + "Private.diag")
        try write(home, gradle + "build-cache-1.lock")
        try write(home, ".gradle/.tmp/other.bin")
        try write(home, registry + "personal.crate")
        try write(home, ".cargo/registry/cache/private/example-1.2.3.crate")
        try write(home, partial)
        try write(home, "Library/Application Support/MobileSync/Backup/Device/Manifest.plist")
        let scan = try store.scan(includeManaged: false, includeDownloads: false)
        XCTAssertFalse(scan.simulatorUnavailable)
        XCTAssertEqual(Set(scan.entries.compactMap(\.selection).map(\.url)), [crate, cache, temp, report])
        XCTAssertEqual(scan.entries.count, 4)
        let ignored = IgnoreList(paths: [crate.path, cache.path, temp.path, report.path])
        XCTAssertTrue(try store.scan(ignoring: ignored, includeManaged: false, includeDownloads: false).entries.isEmpty)
        XCTAssertTrue(try AdvancedStorage(home: home).scan(includeManaged: false).entries.isEmpty)
    }

    func testRecheckPreservesOtherAppAndRejectsUnknownContents() throws {
        let home = try fixture()
        let store = storage(home)
        for rule in CleanupRules.managerApps.prefix(2) {
            try SignedCacheFixture.create(home, folder: rule.folder, id: rule.bundle)
        }
        let report = try store.scan(includeManaged: false) { $0 == "com.tinyspeck.slackmacgap" }
        XCTAssertEqual(report.applications.map(\.id), ["Code"])
        XCTAssertEqual(report.cacheIssues.first?.state, .running)
        let fresh = try store.recheck("Slack", in: report, ignoring: .init()) { _ in false }
        XCTAssertEqual(fresh.applications.count, 2)
        XCTAssertTrue(fresh.applications.allSatisfy(\.verified))
        try write(home, "Library/Application Support/Slack/GPUCache/session.sqlite")
        let changed = try store.recheck("Slack", in: fresh, ignoring: .init()) { _ in false }
        XCTAssertEqual(changed.applications.map(\.id), ["Code"])
        XCTAssertEqual(changed.cacheIssues.first?.state, .protected)
        XCTAssertThrowsError(try store.recheck("../Documents", in: fresh, ignoring: .init()) { _ in false })
    }

    func testDesktopApplicationCacheGuardsRunStateAndLayout() throws {
        let home = try fixture()
        let store = storage(home)
        try SignedCacheFixture.create(home, folder: "Slack", id: "com.tinyspeck.slackmacgap", cache: false)
        let gpu = "Library/Application Support/Slack/GPUCache/"
        let marker = try write(home, gpu + "index")
        XCTAssertTrue(try store.scan { _ in false }.entries.isEmpty)
        try write(home, gpu + "data_0")
        try write(home, "Library/Application Support/Unknown/GPUCache/index")
        try write(home, "Library/Application Support/Unknown/GPUCache/data_0")
        XCTAssertTrue(try store.scan().entries.isEmpty)
        let found = try store.scan { _ in false }.entries
        XCTAssertEqual(found.map(\.kind), [.app])
        let selection = try XCTUnwrap(found.first?.selection)
        XCTAssertEqual(selection.url, marker.deletingLastPathComponent())
        let running: @Sendable (String) -> Bool = { $0 == "com.tinyspeck.slackmacgap" }
        XCTAssertTrue(try store.scan(isRunning: running).entries.isEmpty)
        XCTAssertTrue(try store.scan(ignoring: IgnoreList(paths: [marker.path])) { _ in false }.entries.isEmpty)
        XCTAssertNotNil(store.clean([selection], ignoring: .init(), isRunning: running, moveFile: refuse, moveFolder: refuse).first?.failure)
        try write(home, gpu + "user-settings")
        XCTAssertTrue(try store.scan { _ in false }.entries.isEmpty)
        XCTAssertNotNil(store.clean([selection], ignoring: .init(), isRunning: { _ in false }, moveFile: refuse, moveFolder: refuse).first?.failure)
    }

    func testOnlyRecognizedDesktopCachesReceiveReceiptsAndRunningHelpersBlockRecovery() throws {
        let home = try fixture()
        let store = storage(home)
        let bin = home.appending(path: ".Trash", directoryHint: .isDirectory)
        try fm.createDirectory(at: bin, withIntermediateDirectories: true)
        let apps = ["Slack", "Code", "discord", "obsidian"]
        for rule in CleanupRules.desktopApps where apps.contains(rule.folder) {
            try SignedCacheFixture.create(home, folder: rule.folder, id: rule.bundle, cache: false)
        }
        for app in apps + ["Unknown"] {
            let folder = "Library/Application Support/\(app)/GPUCache/"
            try write(home, folder + "index")
            try write(home, folder + "data_0")
        }
        try write(home, "Library/Caches/pip/http-v2/a/response")
        let items = try store.scan { _ in false }.entries.compactMap(\.selection)
        XCTAssertEqual(items.count, 5)
        let results = store.clean(items, ignoring: .init(), isRunning: { _ in false }, moveFile: refuse) { source in
            let destination = bin.appending(component: UUID().uuidString, directoryHint: .isDirectory)
            try self.fm.moveItem(at: source, to: destination)
            return destination
        }
        XCTAssertTrue(results.compactMap(\.failure).isEmpty)
        let outcome = try XCTUnwrap(CleanupOutcome(results.map(ActivityRecord.tool),
            before: .init(available: 100, total: 1000), after: .init(available: 100, total: 1000)))
        XCTAssertEqual(outcome.appCaches.count, 4)
        XCTAssertTrue(outcome.appCaches.allSatisfy { $0.count == 1 && ($0.allocated ?? 0) > 0 })
        XCTAssertEqual(outcome.freeSpaceChange, 0)
        let folders = results.compactMap(\.recovery)
        XCTAssertEqual(Set(folders.map { $0.original.deletingLastPathComponent().lastPathComponent }), Set(apps))
        for receipt in folders {
            XCTAssertTrue(receipt.isFolder)
            XCTAssertThrowsError(try receipt.checkAndRestore(move: false, isRunning: { $0.hasSuffix(".helper") }))
            try receipt.checkAndRestore(move: false, isRunning: { _ in false })
        }
        let first = try XCTUnwrap(folders.first)
        try first.checkAndRestore(move: true, isRunning: { _ in false })
        XCTAssertTrue(fm.fileExists(atPath: first.original.appending(path: "data_0").path))
    }

    func testDeviceAgesAreProtectedAndUseBackupMetadataAndSimulatorBootTime() throws {
        let home = try fixture()
        let root = "Library/Application Support/MobileSync/Backup/Device/"
        try write(home, root + "Manifest.plist")
        let info = try write(home, root + "Info.plist")
        let date = Date(timeIntervalSince1970: 1_600_000_000)
        try PropertyListEncoder().encode(["Last Backup Date": date]).write(to: info)
        let id = UUID().uuidString
        try write(home, "Library/Developer/CoreSimulator/Devices/\(id)/device.plist")
        let inventory = try JSONSerialization.data(withJSONObject: [
            "devices": ["runtime": [["name": "Old", "isAvailable": true, "state": "Shutdown", "udid": id,
                                      "lastBootedAt": "2020-01-01T01:02:03.123Z"],
                                    ["name": "Running", "isAvailable": true, "state": "Booted", "udid": id,
                                     "lastBootedAt": "2020-01-01T01:02:03Z"]]],
            "runtimes": []
        ])
        let rows = try storage(home, inventory: inventory).scan().entries
        XCTAssertEqual(rows.count, 2)
        XCTAssertEqual(rows.first { $0.kind == .inactive }?.name, "Old")
        XCTAssertEqual(rows.first { $0.kind == .backup }?.modified, date)
        XCTAssertTrue(rows.compactMap(\.selection).isEmpty)
    }

    private func runMarker(_ home: URL, id: String) -> [String: Any] {
        ["owner": "codex-harness", "schema": "harness-run-v1", "runId": id, "kind": "qa",
         "host": ProcessInfo.processInfo.hostName, "repo": home.path,
         "resources": ["worktrees": [String](), "images": [], "tmpDirs": []],
         "pid": Int32.max, "pidStart": "Tue Dec 31 00:00:01 2019", "startedAt": "2020-01-01T01:02:03Z"]
    }

    func testReviewSignalsRequireOldMarkedLocalRunWithExitedOwner() throws {
        let home = try fixture()
        let store = AdvancedStorage(home: home)
        for (id, kind, time) in [("old", "qa", "2020-01-01T01:02:03.123456+00:00"),
                                 ("foreign", "unknown", "2020-01-01T01:02:03Z"),
                                 ("bad", "unit", "not-a-date"), ("future", "other", "2100-03-12T01:02:03Z")] {
            let marker = try write(home, ".codex/runs/\(id)/.harness-run.json")
            try write(home, ".codex/runs/\(id)/output")
            var record = runMarker(home, id: id)
            record["startedAt"] = time
            record["kind"] = kind
            try JSONSerialization.data(withJSONObject: record).write(to: marker)
        }
        let result = try store.environments()
        XCTAssertEqual(result.items.filter(\.needsReview).map(\.url.lastPathComponent), ["old"])
        XCTAssertTrue(try store.scan().entries.isEmpty)
    }

    func testRunReviewRequiresValidOwnerIdentityAndAge() throws {
        let home = try fixture()
        let marker = try write(home, ".codex/runs/test/.harness-run.json")
        let start = try Date.ISO8601FormatStyle().parse("2020-01-01T01:02:03Z")
        let valid = runMarker(home, id: "test")
        func review(_ values: [String: Any], age: Double = 7_200) throws -> (detail: String, needsReview: Bool) {
            try JSONSerialization.data(withJSONObject: values).write(to: marker)
            return AdvancedStorage.runDetail(marker.deletingLastPathComponent(), ignoring: .init(),
                                              now: start.addingTimeInterval(age))
        }
        XCTAssertTrue(try review(valid).needsReview)
        XCTAssertFalse(try review(valid, age: 7_199).needsReview)
        for key in valid.keys {
            var missing = valid
            missing[key] = nil
            XCTAssertEqual(try review(missing).detail, "Run status unknown", key)
        }
        let invalid: [String: Any] = ["owner": "other", "host": "foreign-host", "runId": "other", "pid": 1,
            "pidStart": "Mon Dec 31 00:00:01 2019", "resources": ["images": [String]()],
            "startedAt": "2020-01-01T01:02:03Z trailing", "repo": "relative"]
        for (key, value) in invalid {
            var changed = valid
            changed[key] = value
            XCTAssertEqual(try review(changed).detail, "Run status unknown", key)
        }
        var reused = valid
        reused["pid"] = getpid()
        reused["pidStart"] = "Tue Jan  1 00:00:01 2019"
        let status = try review(reused)
        XCTAssertFalse(status.needsReview)
        XCTAssertEqual(status.detail, "PID start differs · Owner unverified")
    }

    func testOnlyOldRecognizedCachesAndPartialInstallersAreSelectable() throws {
        let home = try fixture()
        let download = try write(home, brew)
        try write(home, ".npm/_cacache/content-v2/sha512/11/pkg")
        try write(home, ".npm/_cacache/index-v5/key")
        try write(home, "Library/Caches/Yarn/v6/npm-test-1.0/node_modules/test/package.json")
        try write(home, ".yarn/berry/cache/tool-npm-0.1.1-12345678aa.zip")
        try write(home, "Library/Caches/pnpm/metadata-v1.3/registry.npmjs.org/test.json")
        try write(home, "Library/Caches/pip/http-v2/5/1/2/0/0/a1")
        try write(home, partial)
        try write(home, "Downloads/Personal.part")
        try write(home, "Downloads/Test.pkg")
        try write(home, "Library/Caches/Homebrew/downloads/Personal.tar.gz")
        try write(home, ".npm/token")
        try write(home, "Library/Caches/pnpm/metadata-local/data")
        // The creation date protects freshly downloaded items with old modification dates.
        try fm.setAttributes([.modificationDate: Date().addingTimeInterval(-42 * 86_400)], ofItemAtPath: download.path)
        XCTAssertTrue(try AdvancedStorage(home: home).scan().entries.isEmpty)
        let entries = try storage(home).scan().entries
        XCTAssertEqual(entries.count, 7)
        XCTAssertEqual(Set(entries.map(\.kind)), [.npm, .homebrew, .yarn, .pnpm, .pip, .installer])
        XCTAssertEqual(entries.compactMap(\.selection).count, 7)
        let scanner = CoveCore.Scanner(home: home)
        XCTAssertFalse(scanner.permitsMove(from: download.deletingLastPathComponent(), scope: .cleanup))
        XCTAssertFalse(try scanner.scan(.cleanup).groups.flatMap(\.files).contains { $0.url == download })
    }

    func testSharedStoresBackupsAndXcodeDataAlwaysStayProtected() throws {
        let home = try fixture()
        let id = UUID().uuidString
        let runtime = "com.apple.CoreSimulator.SimRuntime."
        let inventory = try JSONSerialization.data(withJSONObject: [
            "devices": ["old": [["name": "Old phone", "isAvailable": false, "udid": id, "dataPathSize": 8192],
                                ["name": "Available", "isAvailable": true, "udid": id]]],
            "runtimes": ["iOS-17", "iOS-18", "watchOS-10"].map { name in
                ["name": name, "version": String(name.suffix(2)), "identifier": runtime + name,
                 "bundlePath": "/mock", "isAvailable": true] as [String: Any]
            }
        ])
        let archiveFile = try write(home, archive + "/Info.plist")
        try write(home, "Library/Developer/CoreSimulator/Devices/\(id)/device.plist")
        try write(home, "Library/Application Support/MobileSync/Backup/Device000/Manifest.plist")
        try write(home, "Library/Developer/Xcode/iOS DeviceSupport/iOS 17/Symbols/Sample")
        try write(home, "Library/pnpm/store/v3/files/shared")
        let store = storage(home, inventory: inventory)
        let report = try store.scan()
        XCTAssertFalse(report.simulatorUnavailable)
        XCTAssertEqual(report.entries.count, 6)
        XCTAssertEqual(Set(report.entries.map(\.kind)), [.backup, .archive, .support, .store, .simulator, .runtime])
        XCTAssertTrue(report.entries.compactMap(\.selection).isEmpty)
        XCTAssertEqual(report.entries.first { $0.kind == .runtime }?.name, "iOS-17")
        let injected = try XCTUnwrap(ToolItem.capture(archiveFile.deletingLastPathComponent(), label: "Archive"))
        let result = store.clean([injected], ignoring: .init(), moveFile: refuse, moveFolder: refuse)
        XCTAssertNotNil(result.first?.failure)
        XCTAssertTrue(try storage(home, inventory: Data()).scan().simulatorUnavailable)
    }

    func testIgnoreStaleBusyAndReplacedParentsCannotMove() throws {
        let home = try fixture()
        let store = storage(home)
        let file = try write(home, partial)
        let cache = try write(home, "Library/Caches/pip/http-v2/a/response")
        let items = try store.scan().entries.compactMap(\.selection)
        XCTAssertEqual(items.count, 2)
        let rules = IgnoreList(paths: [file.path, cache.path])
        XCTAssertTrue(try store.scan(ignoring: rules).entries.isEmpty)
        XCTAssertEqual(store.clean(items, ignoring: rules, moveFile: refuse, moveFolder: refuse).compactMap(\.failure).count, 2)
        let held = try FileHandle(forReadingFrom: file)
        defer { try? held.close() }
        let fragment = try XCTUnwrap(items.first { $0.url == file })
        XCTAssertNotNil(store.clean([fragment], ignoring: .init(), moveFile: refuse, moveFolder: refuse).first?.failure)
        try held.close()
        try write(home, "Library/Caches/pip/http-v2/a/response")
        try write(home, partial)
        XCTAssertEqual(store.clean(items, ignoring: .init(), moveFile: refuse, moveFolder: refuse).compactMap(\.failure).count, 2)
        let parent = home.appending(path: "Downloads")
        let moved = home.appending(path: "elsewhere")
        try fm.moveItem(at: parent, to: moved)
        try fm.createSymbolicLink(at: parent, withDestinationURL: moved)
        try write(home, "Library/Caches/pip/http-v2/.git")
        XCTAssertTrue(try store.scan().entries.isEmpty)
        XCTAssertNotNil(store.clean([fragment], ignoring: .init(), moveFile: refuse, moveFolder: refuse).first?.failure)
    }

    func testOnlyConfirmedSelectionMovesToInjectedDestination() throws {
        let home = try fixture()
        let store = storage(home)
        let file = try write(home, partial)
        let kept = try write(home, brew)
        let selected = try XCTUnwrap(store.scan().entries.first { $0.kind == .installer }?.selection)
        let destination = home.appending(path: "simulated-bin")
        let result = store.clean([selected], ignoring: .init(), moveFile: { source in
            XCTAssertEqual(source, file)
            try fm.moveItem(at: source, to: destination)
            return nil
        }, moveFolder: refuse)
        XCTAssertNil(try XCTUnwrap(result.first).failure)
        XCTAssertTrue(fm.fileExists(atPath: destination.path))
        XCTAssertTrue(fm.fileExists(atPath: kept.path))
    }

    func testNestedLinksAndNewlyModifiedEntriesExcludeWholeCache() throws {
        let home = try fixture()
        let store = storage(home)
        let cache = try write(home, "Library/Caches/pip/http-v2/a/response")
        let reviewed = try XCTUnwrap(store.scan().entries.first?.selection)
        let link = cache.deletingLastPathComponent().appending(path: "linked")
        let other = try write(home, "keep")
        try fm.createSymbolicLink(at: link, withDestinationURL: other)
        XCTAssertTrue(try store.scan().entries.isEmpty)
        try fm.removeItem(at: link)
        try fm.setAttributes([.modificationDate: Date().addingTimeInterval(3 * 86_400)], ofItemAtPath: cache.path)
        XCTAssertTrue(try store.scan().entries.isEmpty)
        let result = store.clean([reviewed], ignoring: .init(), moveFile: refuse, moveFolder: refuse)
        XCTAssertNotNil(result.first?.failure)
    }

    func testCacheReceiptsOnlyOfferPutBackForReopenablePaths() throws {
        let home = try fixture()
        let store = storage(home)
        let bin = home.appending(path: ".Trash", directoryHint: .isDirectory)
        try fm.createDirectory(at: bin, withIntermediateDirectories: true)
        try write(home, ".yarn/berry/cache/demo-npm-1.0-12345678-10c0.zip")
        let installer = try write(home, partial)
        let items = try store.scan().entries.compactMap(\.selection)
        XCTAssertEqual(items.count, 2)
        let results = store.clean(items, ignoring: .init(), moveFile: { url in
            return try TrashRecovery.record(url, bin: bin) { source in
                let target = bin.appending(component: source.lastPathComponent)
                try fm.moveItem(at: source, to: target)
                return target
            }
        }, moveFolder: refuse)
        XCTAssertTrue(results.compactMap(\.failure).isEmpty)
        XCTAssertEqual(results.compactMap(\.recovery?.original), [installer])
    }

    func testGoBuildCachesRequireGeneratedEntriesWithMatchingShardAndAge() throws {
        let home = try fixture()
        let store = storage(home)
        let prefix = "Library/Caches/go-build/"
        let valid = try write(home, prefix + "aa/" + String(repeating: "a", count: 64) + "-d")
        try write(home, prefix + "bb/" + String(repeating: "b", count: 64) + "-a")
        try write(home, prefix + "bb/source.go")
        try write(home, prefix + "cc/" + String(repeating: "d", count: 64) + "-d")
        XCTAssertTrue(try AdvancedStorage(home: home).scan().entries.isEmpty)
        let entries = try store.scan().entries
        XCTAssertEqual(entries.map(\.kind), [.go])
        let selection = try XCTUnwrap(entries.first?.selection)
        XCTAssertEqual(selection.url, valid.deletingLastPathComponent())
        XCTAssertFalse(CoveCore.Scanner(home: home).permitsMove(from: selection.url, scope: .cleanup))
        try write(home, prefix + "aa/private")
        let result = store.clean([selection], ignoring: .init(), moveFile: refuse, moveFolder: refuse)
        XCTAssertNotNil(result.first?.failure)
    }

    func testVirtualDisksRunsAndWorktreesAreMeasuredWithoutOfferingCleanup() throws {
        let home = try fixture()
        let store = storage(home)
        let docker = try write(home, "Library/Containers/com.docker.docker/Data/vms/0/data/Docker.raw")
        let lima = try write(home, ".lima/_disks/project/datadisk")
        let colima = try write(home, ".colima/_lima/default/diffdisk")
        let worktree = try write(home, ".codex/worktrees/demo/project/.git")
        let marker = try write(home, ".codex/runs/test/.harness-run.json")
        let process = try XCTUnwrap(AppUsage.read(pid: getpid()))
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.dateFormat = "EEE MMM d HH:mm:ss yyyy"
        var active = runMarker(home, id: "test")
        active["pid"] = getpid()
        active["pidStart"] = format.string(from: Date(timeIntervalSince1970: TimeInterval(process.startSeconds)))
        active["startedAt"] = Date.now.ISO8601Format()
        try JSONSerialization.data(withJSONObject: active).write(to: marker)
        try write(home, ".codex/runs/test/output/file")
        try write(home, ".codex/runs/other/unmarked")
        try write(home, ".codex/evidence/keep")
        let linked = colima.deletingLastPathComponent().appending(path: "basedisk")
        try fm.createSymbolicLink(at: linked, withDestinationURL: docker)
        let report = try store.environments()
        XCTAssertEqual(report.items.count, 6)
        XCTAssertTrue(Set(report.items.map(\.url)).isSuperset(of: [docker, lima, colima]))
        XCTAssertEqual(report.items.first { $0.url.lastPathComponent == "test" }?.detail, "Owner PID in use")
        XCTAssertEqual(report.items.first { $0.url.lastPathComponent == "other" }?.detail, "Run status unknown")
        XCTAssertEqual(report.items.first { $0.url == lima }?.bytes, FileItem.capture(lima)?.allocated)
        let ignored = IgnoreList(paths: [docker.path, worktree.path, marker.path])
        let remaining = try store.environments(ignoring: ignored)
        XCTAssertEqual(Set(remaining.items.map { $0.url.lastPathComponent }), ["diffdisk", "datadisk", "other"])
        let forged = try XCTUnwrap(ToolItem.capture(lima, label: "Disk"))
        let result = store.clean([forged], ignoring: .init(), moveFile: refuse, moveFolder: refuse)
        XCTAssertNotNil(result.first?.failure)
    }

    func testManualProjectMeasurementExcludesSourceAndRejectsLinks() throws {
        let home = try fixture()
        let project = home.appending(path: "code", directoryHint: .isDirectory)
        try write(project, ".git/HEAD")
        try write(project, "source.swift")
        try write(project, ".build/output")
        try write(project, "node_modules/package/index.js")
        try write(project, ".worktrees/app/.git")
        try fm.createSymbolicLink(at: project.appending(path: "dist"), withDestinationURL: home)
        let store = storage(home)
        let report = try store.environments(project: project)
        XCTAssertEqual(Set(report.items.map(\.name)), [".build", "node_modules", ".worktrees"])
        XCTAssertEqual(report.skipped, 1)
        XCTAssertThrowsError(try store.environments(project: home))
        XCTAssertThrowsError(try store.environments(project: project.appending(path: ".git")))
        XCTAssertNotNil(try AdvancedStorage.environmentBytes(project, home: home, ignoring: .init()))
    }
}
