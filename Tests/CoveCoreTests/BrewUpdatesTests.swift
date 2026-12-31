import Foundation
import os
import XCTest
@testable import CoveCore

final class BrewUpdatesTests: XCTestCase {
    private struct Sample: Sendable {
        let root: URL
        var name = "Example"
        var token: String { name.lowercased() }
        var filename: String { name + ".app" }
        var applications: URL { root.appending(path: "Applications", directoryHint: .isDirectory) }
        var app: URL { applications.appending(path: filename, directoryHint: .isDirectory) }
        var base: URL { root.appending(path: "Caskroom/" + token) }
        var receipt: URL { base.appending(path: ".metadata/INSTALL_RECEIPT.json") }
        func definition(_ version: String) -> URL {
            base.appending(path: ".metadata/\(version)/20261225000000.000/Casks/\(token).json")
        }

        func install(_ version: String, tap: String = "homebrew/cask", bundleID: String = "org.example.app") throws {
            let fm = FileManager.default
            try fm.createDirectory(at: receipt.deletingLastPathComponent(), withIntermediateDirectories: true)
            let previous = base.appending(path: ".metadata/1.0")
            if version != "1.0", fm.fileExists(atPath: previous.path) { try fm.removeItem(at: previous) }
            let record: [String: Any] = [
                "source": ["tap": tap, "version": version], "uninstall_flight_blocks": false,
                "uninstall_artifacts": [["app": [filename]]]
            ]
            try JSONSerialization.data(withJSONObject: record).write(to: receipt, options: .atomic)
            try fm.createDirectory(at: definition(version).deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("{}".utf8).write(to: definition(version))
            let link = base.appending(path: version).appending(path: filename, directoryHint: .notDirectory)
            try fm.createDirectory(at: link.deletingLastPathComponent(), withIntermediateDirectories: true)
            try fm.createSymbolicLink(atPath: link.path, withDestinationPath: app.path)
            try writePlist(version, bundleID: bundleID)
        }

        func writePlist(_ version: String, bundleID: String = "org.example.app") throws {
            let plist = app.appending(path: "Contents/Info.plist")
            try FileManager.default.createDirectory(at: plist.deletingLastPathComponent(), withIntermediateDirectories: true)
            let contents = ["CFBundleIdentifier": bundleID, "CFBundleShortVersionString": version,
                            "CFBundlePackageType": "APPL", "CFBundleExecutable": "Example"]
            try PropertyListEncoder().encode(contents).write(to: plist, options: .atomic)
        }

        func backend(latest: String = "2.0", pinned: Bool = false,
                     edit: @escaping @Sendable (inout [String: Any]) -> Void = { _ in },
                     onUpgrade: @escaping @Sendable () throws -> Void = { XCTFail("Unexpected upgrade") }) -> BrewUpdates {
            BrewUpdates(prefix: root, applications: applications) { args in
                let token = "homebrew/cask/" + self.token
                if args == ["upgrade", "--cask", "--no-quit", "--require-sha", "--skip-cask-deps", token] {
                    try onUpgrade()
                    return Data()
                }
                var record: [String: Any]
                if args == ["outdated", "--cask", "--json=v2", token] {
                    record = ["name": self.token, "installed_versions": ["1.0"], "current_version": latest, "pinned": pinned]
                } else if args == ["info", "--cask", "--json=v2", token] {
                    record = [
                        "token": self.token, "tap": "homebrew/cask", "installed": "1.0", "version": latest,
                        "pinned": false, "disabled": false, "sha256": String(repeating: "a", count: 64),
                        "artifacts": [["app": [filename], "target": app.path], ["zap": []]],
                        "depends_on": ["macos": [">=": ["14"]]]
                    ]
                    edit(&record)
                } else {
                    XCTFail("Unexpected Homebrew arguments")
                    throw CocoaError(.fileReadUnknown)
                }
                return try JSONSerialization.data(withJSONObject: ["casks": [record]])
            }
        }
    }

    func testManagerReadsHomebrewReceiptWithoutRunningBrew() throws {
        let sample = Sample(root: try fixture())
        try sample.install("1.0")
        let executable = sample.app.appending(path: "Contents/MacOS/Example")
        try FileManager.default.createDirectory(at: executable.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("fixture".utf8).write(to: executable)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path)
        let apps = Applications(home: sample.root.appending(path: "Home"), applications: sample.applications)
        let brew = BrewUpdates(prefix: sample.root, applications: sample.applications) { _ in
            XCTFail("A local inventory must not contact Homebrew")
            return Data()
        }
        let report = try apps.manager(measuring: .name, ignoring: .init(), brew: brew)
        XCTAssertEqual(report.sources[sample.app], "Homebrew receipt")
    }

    func testAmbiguousInstalledDefinitionsDoNotInvokeHomebrew() throws {
        let sample = Sample(root: try fixture())
        try sample.install("1.0")
        let other = sample.base.appending(path: ".metadata/0.9/20261226000000.000/Casks")
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        try Data().write(to: other.appending(path: "example.rb"))
        let brew = BrewUpdates(prefix: sample.root, applications: sample.applications) { _ in
            XCTFail("Ambiguous definitions must be rejected locally")
            return Data()
        }
        XCTAssertEqual(try brew.scan().skipped, 1)
    }

    private func applicationFixture() throws -> Sample {
        let sample = Sample(root: try fixture())
        try sample.install("1.0")
        let executable = sample.app.appending(path: "Contents/MacOS/Example")
        try FileManager.default.createDirectory(at: executable.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("fixture".utf8).write(to: executable)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path)
        return sample
    }

    @MainActor func testIndependentChannelsAndConflictingCatalogIdentity() async throws {
        let sample = try applicationFixture()
        let apps = Applications(home: sample.root.appending(path: "Home"), applications: sample.applications)
        let offline = AppCatalog { throw URLError(.notConnectedToInternet) }
        let result = try await UpdateCheck.run(apps: apps, catalog: offline, brew: sample.backend()) { _, _ in }
        XCTAssertEqual(result.rows.count, 1)
        XCTAssertEqual(result.warnings.count, 1)
        XCTAssertTrue(result.catalogFailed)
        XCTAssertTrue(result.excluding(["org.example.app"]).rows.isEmpty)
        XCTAssertEqual(result.rows.first?.upgrade?.latest, "2.0")
        let other = AppCatalog {
            Data("""
            [{"token":"another","tap":"homebrew/cask","disabled":false,"deprecated":false,"version":"1.5",
              "artifacts":[{"app":["Example.app"]},{"uninstall":[{"quit":"org.example.app"}]}]}]
            """.utf8)
        }
        let conflict = try await UpdateCheck.run(apps: apps, catalog: other, brew: sample.backend()) { _, _ in }
        XCTAssertNil(conflict.rows.first?.upgrade)
        XCTAssertEqual(conflict.rows.first?.catalog?.latest, "1.5")
        XCTAssertNil(conflict.rows.first?.releaseNotes)
        XCTAssertFalse(conflict.catalogFailed)
    }

    @MainActor func testPublisherMetadataCanVetoButNeverAuthorizeABrewUpgrade() async throws {
        let sample = Sample(root: try fixture(), name: "Rectangle")
        try sample.install("1.0", bundleID: "com.knollsoft.Rectangle")
        let executable = sample.app.appending(path: "Contents/MacOS/Example")
        try FileManager.default.createDirectory(at: executable.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("fixture".utf8).write(to: executable)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path)
        let apps = Applications(home: sample.root.appending(path: "Home"), applications: sample.applications)
        for (version, minOS, pinned, eligible) in [("2.0", "12", false, true), ("2.1", "12", false, false),
                                                ("2.0", "999", false, false), ("2.0", "12", true, false)] {
            var catalog = AppCatalog { throw URLError(.notConnectedToInternet) }
            catalog.fetchRelease = { _ in
                Data("""
                <rss xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle"><channel><item>
                <sparkle:minimumSystemVersion>\(minOS)</sparkle:minimumSystemVersion>
                <enclosure sparkle:version="\(version)"/></item></channel></rss>
                """.utf8)
            }
            let report = try await UpdateCheck.run(apps: apps, catalog: catalog, brew: sample.backend(pinned: pinned),
                                                   includePublishers: true) { _, _ in }
            let row = try XCTUnwrap(report.rows.first)
            XCTAssertEqual(row.release?.version, version)
            XCTAssertEqual(row.incompatible, minOS == "999")
            XCTAssertEqual(row.upgrade != nil, eligible)
        }
    }

    func testSmartRunRechecksExpiredSelectionsAndCanStopBeforeUpgrade() async throws {
        let home = try fixture()
        let sample = Sample(root: home)
        try sample.install("1.0")
        let brew = sample.backend(onUpgrade: { try sample.install("2.0") })
        let upgrade = try XCTUnwrap(brew.scan().updates.first)
        let agents = home.appending(path: "Library/LaunchAgents")
        try FileManager.default.createDirectory(at: agents, withIntermediateDirectories: true)
        let url = agents.appending(path: "org.example.Helper.plist")
        let plist = ["Label": "org.example.Helper", "Program": "/usr/bin/true"]
        try PropertyListEncoder().encode(plist).write(to: url)
        let startup = StartupItems(home: home, library: home.appending(path: "Shared")) { command in
            XCTAssertEqual(command.first, "print-disabled")
            return "disabled services = {\n}"
        }
        let item = try XCTUnwrap(startup.scan().items.first)
        let plan = try XCTUnwrap(CarePlan(cleanup: nil, helpers: [item], refresh: false, upgrades: [.brew(upgrade)]))
        XCTAssertNil(CarePlan(cleanup: nil, helpers: [item, item], refresh: false, upgrades: []))
        XCTAssertNil(CarePlan(cleanup: nil, helpers: [], refresh: false, upgrades: []))
        XCTAssertNil(CarePlan(cleanup: nil, helpers: [], refresh: false, upgrades: [.brew(upgrade), .brew(upgrade)]))
        XCTAssertEqual(plan.count, 2)
        XCTAssertTrue(plan.conflicts(with: IgnoreList(paths: [url.path])))
        let step = try XCTUnwrap(CareItinerary(plan, batch: nil, before: nil).steps.first)
        XCTAssertTrue(step.matches(item))
        try PropertyListEncoder().encode(plist).write(to: url, options: .atomic)
        XCTAssertFalse(step.matches(try XCTUnwrap(startup.scan().items.first)))
        try Data("changed".utf8).write(to: url)
        func run(stop: Bool) async -> [ActivityRecord] {
            let stopping = OSAllocatedUnfairLock(initialState: false)
            return await plan.execute(ignoring: .init(), browsers: BrowserStorage(home: home), xcode: XcodeStorage(home: home),
                                mail: MailDownloads(home: home), startup: startup, malware: MalwareScanner(home: home),
                                brew: brew, isRunning: { _ in false }, xcodeIsBusy: { false },
                                shouldStop: { stopping.withLock { $0 } }) { _, _ in
                if stop { stopping.withLock { $0 = true } }
            }
        }
        let stopped = await run(stop: true)
        XCTAssertEqual(stopped.map(\.kind), [.startupOff])
        XCTAssertTrue(stopped.first?.failed == true)
        XCTAssertEqual(try brew.scan().updates.first, upgrade)
        let continued = await run(stop: false)
        XCTAssertEqual(continued.map(\.kind), [.startupOff, .upgrade])
        XCTAssertEqual(continued.map(\.failed), [true, false])
    }

    func testOnlyReviewedOfficialCaskIsUpgradedAndVerified() throws {
        let sample = Sample(root: try fixture())
        try sample.install("1.0")
        let brew = sample.backend(onUpgrade: { try sample.install("2.0") })
        let report = try brew.scan()
        let update = try XCTUnwrap(report.updates.first)
        XCTAssertEqual(report.skipped, 0)
        XCTAssertEqual(update.appURL, sample.app)
        XCTAssertEqual(update.bundleID, "org.example.app")
        XCTAssertEqual(update.installed, "1.0")
        XCTAssertEqual(update.latest, "2.0")
        try brew.upgrade(update) { $0 != sample.app }
        XCTAssertThrowsError(try brew.upgrade(update) { _ in false })
    }

    func testUnknownTokensThirdPartyReceiptsAndMissingLinksNeverReachBrew() throws {
        let sample = Sample(root: try fixture())
        let brew = BrewUpdates(prefix: sample.root, applications: sample.applications) { _ in
            XCTFail("No qualifying casks")
            return Data()
        }
        XCTAssertEqual(try brew.scan().skipped, 0)
        try sample.install("1.0", tap: "other/vendor")
        let fm = FileManager.default
        try fm.createDirectory(at: sample.base.deletingLastPathComponent().appending(path: "--force"),
                               withIntermediateDirectories: true)
        XCTAssertEqual(try brew.scan().skipped, 2)
        try sample.install("1.1")
        let saved = sample.definition("1.1")
        try fm.moveItem(at: saved, to: saved.deletingPathExtension().appendingPathExtension("rb"))
        XCTAssertEqual(try brew.scan().skipped, 2)
        try Data("{}".utf8).write(to: saved)
        try fm.removeItem(at: sample.base.appending(path: "1.1/Example.app", directoryHint: .notDirectory))
        XCTAssertEqual(try brew.scan().skipped, 2)
    }

    func testUnsafeMetadataPinnedOrOlderReleasesAreSkipped() throws {
        let sample = Sample(root: try fixture())
        try sample.install("1.0")
        for brew in [
            sample.backend(pinned: true), sample.backend(latest: "0.8"), sample.backend(latest: "latest"),
            sample.backend(latest: "1.0,200"), sample.backend(edit: { $0["sha256"] = "no_check" }),
            sample.backend(edit: { $0["tap"] = "other/tap" }), sample.backend(edit: { $0["auto_updates"] = true }),
            sample.backend(edit: { $0["depends_on"] = ["cask": ["other"]] }),
            sample.backend(edit: { $0["artifacts"] = [["app": ["Example.app"]], ["pkg": ["script.pkg"]]] }),
            sample.backend(edit: { $0["artifacts"] = [["app": ["../Example.app"]]] })
        ] {
            let report = try brew.scan()
            XCTAssertTrue(report.updates.isEmpty)
            XCTAssertEqual(report.skipped, 1)
        }
    }

    func testReviewExpiresIfAppReceiptOrCandidateChanges() throws {
        let sample = Sample(root: try fixture())
        try sample.install("1.0")
        let brew = sample.backend()
        let update = try XCTUnwrap(brew.scan().updates.first)
        XCTAssertThrowsError(try brew.upgrade(update) { _ in true })
        XCTAssertThrowsError(try sample.backend(latest: "2.1").upgrade(update) { _ in false })
        let changed = sample.backend(edit: { $0["sha256"] = String(repeating: "b", count: 64) })
        XCTAssertThrowsError(try changed.upgrade(update) { _ in false })
        try Data(contentsOf: sample.receipt).write(to: sample.receipt, options: .atomic)
        XCTAssertThrowsError(try brew.upgrade(update) { _ in false })
        let refreshed = try XCTUnwrap(brew.scan().updates.first)
        XCTAssertThrowsError(try brew.upgrade(refreshed) { _ in
            // An independent self-update completes during the final running-app lookup.
            do { try sample.writePlist("3.0") } catch { XCTFail("Could not change fixture") }
            return false
        })
        XCTAssertTrue(try brew.scan().updates.isEmpty)
    }

    func testOnlySupportedCaskRequirementsAreEligible() {
        let os = OperatingSystemVersion(majorVersion: 14, minorVersion: 1, patchVersion: 0)
        let universal: [[String: Any]] = [["type": "intel", "bits": 64], ["type": "arm", "bits": 64]]
        XCTAssertNotNil(BrewUpdates.compatibleRequirements(["macos": [">=": ["14.1"]], "arch": universal], os: os))
        XCTAssertNil(BrewUpdates.compatibleRequirements(["macos": [">=": ["14.2"]]], os: os))
        XCTAssertNil(BrewUpdates.compatibleRequirements(["macos": ["<": ["15"]]], os: os))
        XCTAssertNil(BrewUpdates.compatibleRequirements(["macos": [">=": ["invalid"]]], os: os))
        XCTAssertNil(BrewUpdates.compatibleRequirements(["formula": ["something"]], os: os))
        XCTAssertNil(BrewUpdates.compatibleRequirements(["arch": [["type": "arm", "bits": 32]]], os: os))
        #if arch(arm64)
        XCTAssertNil(BrewUpdates.compatibleRequirements(["arch": [universal[0]]], os: os))
        #else
        XCTAssertNil(BrewUpdates.compatibleRequirements(["arch": [universal[1]]], os: os))
        #endif
    }

    @MainActor func testSavedQueueRequiresAnExactFreshOffer() async throws {
        let sample = try applicationFixture()
        let apps = Applications(home: sample.root.appending(path: "Home"), applications: sample.applications)
        let offline = AppCatalog { throw URLError(.notConnectedToInternet) }
        let report = try await UpdateCheck.run(apps: apps, catalog: offline, brew: sample.backend()) { _, _ in }
        let item = try XCTUnwrap(report.rows.first?.installable)
        var pending = PendingUpdates()
        pending.begin(try XCTUnwrap(UpdateQueue([item])))
        pending.record(ActivityRecord(.upgrade, title: "Example", failure: "Failed"), for: item)
        pending.record(ActivityRecord(.upgrade, title: "Example", updateSkip: "Stopped"), for: item)
        var restored = PendingUpdates(saved: pending.saved)
        XCTAssertEqual(restored.names, ["Example.app"])
        XCTAssertNil(restored.recheck(report.excluding([item.bundleID])))
        let changed = try await UpdateCheck.run(apps: apps, catalog: offline, brew: sample.backend(latest: "3.0")) { _, _ in }
        XCTAssertNil(restored.recheck(changed))
        let home = sample.root.appending(path: "Home")
        try FileManager.default.createDirectory(at: home.appending(path: "Library/Application Support"), withIntermediateDirectories: true)
        let tasks = try XCTUnwrap(CarePlan(cleanup: nil, helpers: [], refresh: true, upgrades: [item]))
        let history = await ActivityHistory.load(home: home)
        let saved = try await history.planning(tasks, before: .init(available: 10, total: 100))
        let step = try XCTUnwrap(saved.itinerary?.steps.last)
        XCTAssertTrue(step.matches(item))
        XCTAssertFalse(step.matches(try XCTUnwrap(changed.rows.first?.installable)))
        let reserved = try await saved.reservingStep(step.id)
        let interrupted = await ActivityHistory.load(home: home)
        XCTAssertEqual(interrupted.itinerary?.steps.last?.state, .uncertain)
        do { _ = try await interrupted.reservingStep(step.id); XCTFail("Repeated uncertain task") } catch {}
        let done = await reserved.adding([ActivityRecord(.upgrade, title: "Example")], step: step.id)
        XCTAssertEqual(done.itinerary?.change(.init(available: 15, total: 100)), 5)
        let resumed = await ActivityHistory.load(home: home)
        XCTAssertEqual(resumed.itinerary?.steps.last?.state, .completed)
        XCTAssertEqual(resumed.itinerary?.steps.first?.state, .pending)
        do { _ = try await resumed.reservingStep(step.id); XCTFail("Repeated completed task") } catch {}
        let expired = await ActivityHistory.load(home: home, now: .now.addingTimeInterval(604801))
        XCTAssertNil(expired.itinerary)
        XCTAssertEqual(restored.recheck(report)?.items, [item])
        restored.record(ActivityRecord(.upgrade, title: "Example"), for: item)
        XCTAssertNil(restored.saved)
        try sample.install("2.0")
        let resolved = try await UpdateCheck.run(apps: apps, catalog: offline, brew: nil) { _, _ in }
        XCTAssertNil(pending.recheck(resolved))
        XCTAssertNil(pending.saved)
        XCTAssertNil(PendingUpdates(saved: Data("corrupted".utf8)).saved)
    }

    func testQuitMustActuallyCloseAppBeforeUpdate() async throws {
        let sample = Sample(root: try fixture())
        try sample.install("1.0")
        let update = try XCTUnwrap(sample.backend().scan().updates.first)
        let queue = try XCTUnwrap(UpdateQueue([.brew(update)]))
        let backend = sample.backend(onUpgrade: { try sample.install("2.0") })
        let refused = await queue.install(using: backend, isRunning: { _ in true }, quit: { _ in },
                                          shouldStop: { false }) { _, _ in }
        XCTAssertEqual(refused.first?.updateSkip, "App is running")
        let running = OSAllocatedUnfairLock(initialState: true)
        let events = OSAllocatedUnfairLock(initialState: [Bool]())
        let records = await queue.install(using: backend, isRunning: { _ in running.withLock { $0 } },
            quit: { _ in running.withLock { $0 = false } },
            change: { _, result in events.withLock { $0.append(result != nil) } },
            shouldStop: { false }) { _, _ in }
        XCTAssertEqual(events.withLock { $0 }, [false, true])
        XCTAssertEqual(CleanupOutcome(records)?.completed, 1)
    }

    func testQueueRechecksEveryAppAndStopsSafely() async throws {
        let first = Sample(root: try fixture())
        let second = Sample(root: try fixture(), name: "Second")
        try first.install("1.0")
        try second.install("1.0", bundleID: "org.second.app")
        let a = try XCTUnwrap(first.backend().scan().updates.first)
        let b = try XCTUnwrap(second.backend().scan().updates.first)
        XCTAssertNil(UpdateQueue([]))
        XCTAssertNil(UpdateQueue([.brew(a), .brew(a)]))
        let queue = try XCTUnwrap(UpdateQueue([.brew(a), .brew(b)]))
        var progress = [String]()
        let uncertain = await queue.install(using: first.backend(onUpgrade: {}), isRunning: { _ in false },
            shouldStop: { false }) { _, name in progress.append(name) }
        XCTAssertEqual(progress, ["Example"])
        XCTAssertTrue(uncertain[0].failed)
        XCTAssertEqual(uncertain[1].updateSkip, "Previous install unconfirmed")

        progress.removeAll()
        let stopped = await queue.install(using: first.backend(onUpgrade: { try first.install("2.0") }),
            isRunning: { _ in false }, shouldStop: { !progress.isEmpty }) { _, name in progress.append(name) }
        XCTAssertEqual(progress, ["Example"])
        XCTAssertEqual(CleanupOutcome(stopped)?.completed, 1)
        XCTAssertEqual(stopped[1].updateSkip, "Queue stopped")

        let running = await queue.install(using: second.backend(), isRunning: { _ in true },
            shouldStop: { false }) { _, _ in }
        XCTAssertEqual(CleanupOutcome(running)?.skipped, 2)
        let saved = try JSONDecoder().decode([ActivityRecord].self, from: JSONEncoder().encode(running))
        XCTAssertEqual(saved.last?.updateSkip, "App is running")

        // The first receipt is no longer present at this prefix. A preflight failure can safely continue.
        let verified = await queue.install(using: second.backend(onUpgrade: { try second.install("2.0", bundleID: b.bundleID) }), isRunning: { _ in false }, shouldStop: { false }) { _, _ in }
        XCTAssertEqual(verified.map(\.failed), [true, false])
        XCTAssertEqual(CleanupOutcome(verified)?.completed, 1)
    }

    func testCancellationBeforeLaunchPreventsUpgrade() async throws {
        let sample = Sample(root: try fixture())
        try sample.install("1.0")
        let brew = sample.backend()
        let update = try XCTUnwrap(brew.scan().updates.first)
        let task = Task {
            try brew.upgrade(update) { _ in
                withUnsafeCurrentTask { $0?.cancel() }
                return false
            }
        }
        do { try await task.value; XCTFail("Cancelled upgrade returned") }
        catch is CancellationError {}
    }

    func testInvalidOutputAndUnconfirmedInstallAreNeverSuccess() throws {
        let sample = Sample(root: try fixture())
        try sample.install("1.0")
        let malformed = BrewUpdates(prefix: sample.root, applications: sample.applications) { _ in Data("{}".utf8) }
        XCTAssertThrowsError(try malformed.scan())
        let update = try XCTUnwrap(sample.backend().scan().updates.first)
        XCTAssertThrowsError(try sample.backend(onUpgrade: {}).upgrade(update) { _ in false })
        let replaced = sample.backend(onUpgrade: { try sample.install("2.0", bundleID: "org.example.changed") })
        XCTAssertThrowsError(try replaced.upgrade(update) { _ in false })
    }
}
