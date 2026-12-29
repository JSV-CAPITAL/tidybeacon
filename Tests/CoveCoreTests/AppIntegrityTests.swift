import Foundation
import Security
import XCTest
@testable import CoveCore

final class AppIntegrityTests: XCTestCase {
    private let fm = FileManager.default

    @discardableResult
    private func install(_ root: URL, id: String = "org.example.App") throws -> URL {
        let app = root.appending(path: "Apps/\(id).app", directoryHint: .isDirectory)
        let contents = app.appending(path: "Contents")
        try fm.createDirectory(at: contents.appending(path: "MacOS"), withIntermediateDirectories: true)
        let plist = ["CFBundleIdentifier": id, "CFBundlePackageType": "APPL",
                     "CFBundleExecutable": "Example", "CFBundleShortVersionString": "1.0"]
        try PropertyListEncoder().encode(plist).write(to: contents.appending(path: "Info.plist"))
        try fm.copyItem(at: URL(fileURLWithPath: "/usr/bin/true"), to: contents.appending(path: "MacOS/Example"))
        return app
    }

    private func inventory(_ root: URL) -> Applications {
        Applications(home: root, applications: root.appending(path: "Apps", directoryHint: .isDirectory))
    }

    func testAdHocSealAndChangedResourceWithRealSecurityFramework() throws {
        let root = try fixture()
        let app = try install(root)
        let resources = app.appending(path: "Contents/Resources")
        try fm.createDirectory(at: resources, withIntermediateDirectories: true)
        let note = resources.appending(path: "note.txt")
        try Data("original".utf8).write(to: note)
        let sign = Process()
        sign.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
        sign.arguments = ["--force", "--sign", "-", "--timestamp=none", app.path]
        sign.standardInput = FileHandle.nullDevice
        try sign.run()
        sign.waitUntilExit()
        XCTAssertEqual(sign.terminationStatus, 0)
        let check = AppIntegrity()
        let signed = try XCTUnwrap(check.scan(inventory(root)).rows.first)
        XCTAssertEqual(signed.status, .adHoc)
        XCTAssertNil(signed.signer)
        XCTAssertNil(signed.teamID)
        try Data("edited".utf8).write(to: note)
        XCTAssertEqual(try check.scan(inventory(root)).rows.first?.status, .invalid)
    }

    func testChecksOnlyInventoryAndSuppressesUnverifiedIdentities() throws {
        let root = try fixture()
        let target = try install(root)
        try install(root, id: "com.apple.System")
        try install(root, id: "org.diskcove.app")
        try fm.createSymbolicLink(at: root.appending(path: "Apps/Alias.app"), withDestinationURL: target)
        let report = try AppIntegrity { app in
            XCTAssertEqual(app.url, target)
            return IntegrityRow(app: app, status: .verified, signer: "Test signer", teamID: "TEAM123456")
        }.scan(inventory(root))
        XCTAssertEqual(report.skipped, 1)
        XCTAssertEqual(report.inventory.issues.map { $0.url.lastPathComponent }, ["Alias.app"])
        XCTAssertEqual(report.inventory.excluded.count, 2)
        XCTAssertEqual(report.rows.map(\.id), [target])
        let row = try XCTUnwrap(report.rows.first)
        XCTAssertEqual(row.signer, "Test signer")
        XCTAssertEqual(row.teamID, "TEAM123456")
        let untrusted = IntegrityRow(app: row.app, status: .untrusted, signer: "Test signer", teamID: "TEAM123456")
        XCTAssertNil(untrusted.signer)
        XCTAssertNil(untrusted.teamID)
        XCTAssertEqual(AppIntegrity.failure(errSecCSUnsigned), .unsigned)
        XCTAssertEqual(AppIntegrity.failure(errSecCSSignatureUntrusted), .untrusted)
        XCTAssertEqual(AppIntegrity.failure(errSecCSBadNestedCode), .invalid)
        XCTAssertEqual(AppIntegrity.failure(errSecCSSignatureNotVerifiable), .unavailable)
    }

    func testPlistAndExecutableChangesDiscardVerification() throws {
        let root = try fixture()
        try install(root)
        try install(root, id: "org.example.Other")
        let report = try AppIntegrity { app in
            let relative = app.bundleID == "org.example.App" ? "Info.plist" : "MacOS/Example"
            do { try Data("replacement".utf8).write(to: app.url.appending(path: "Contents/\(relative)"), options: .atomic) }
            catch { XCTFail("Couldn’t update fixture") }
            return IntegrityRow(app: app, status: .verified)
        }.scan(inventory(root))
        XCTAssertEqual(report.rows.map(\.status), [.unavailable, .unavailable])
    }

    private func update(_ history: IntegrityHistory, _ root: URL, status: IntegrityRow.Status = .verified,
                        team: String = "EXAMPLE001", ignoring rules: IgnoreList = .init(),
                        full: Bool = true, changes: MalwareChanges = .init()) throws -> IntegrityHistory {
        try history.refreshing(applications: inventory(root),
            startup: StartupItems(home: root, library: root.appending(path: "Shared")) { _ in "disabled services = {\n}" },
            verifier: AppIntegrity { app in IntegrityRow(app: app, status: status, signer: "Example", teamID: team) },
            ignoring: rules, changes: changes, full: full)
    }

    func testManualAndIncrementalChecksAgreeOnVendorAppsAndExecutableReplacement() throws {
        let root = try fixture()
        let original = try install(root)
        let vendor = root.appending(path: "Apps/Vendor", directoryHint: .isDirectory)
        try fm.createDirectory(at: vendor, withIntermediateDirectories: true)
        let nested = vendor.appending(path: "Editor.app", directoryHint: .isDirectory)
        try fm.copyItem(at: original, to: nested)
        let rules = IgnoreList(paths: [original.path])
        let apps = inventory(root)
        let report = try AppIntegrity { app in IntegrityRow(app: app, status: .verified) }.scan(apps, ignoring: rules)
        XCTAssertEqual(report.rows.map(\.id), [nested])
        XCTAssertEqual(report.inventory.readOnly.map(\.url), [nested])
        XCTAssertEqual(try apps.manager(measuring: .name, ignoring: rules).apps.map(\.url), [nested])
        let initial = try update(.init(), root, ignoring: rules)
        XCTAssertEqual(initial.checked, 1)
        XCTAssertEqual(try update(initial, root, ignoring: rules, full: false).checked, 0)
        let executable = nested.appending(path: "Contents/MacOS/Example")
        try Data("replacement".utf8).write(to: executable, options: .atomic)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path)
        XCTAssertEqual(try update(initial, root, ignoring: rules, full: false).checked, 1)
    }

    func testIntegrityHistoryChecksChangesAndPersistsIndependentOfMalwareScanning() throws {
        let root = try fixture()
        let app = try install(root)
        let initial = try update(.init(), root)
        XCTAssertEqual(initial.checked, 1)
        XCTAssertTrue(initial.notices.isEmpty)
        let idle = try update(initial, root, full: false)
        XCTAssertEqual(idle.checked, 0)
        var hints = MalwareChanges()
        hints.receive(app.path + "/Contents/Resources/note.txt", under: [root.appending(path: "Apps").path],
                      apps: true, id: 2, flags: 0)
        let signer = try update(idle, root, team: "EXAMPLE002", full: false, changes: hints)
        XCTAssertEqual(signer.checked, 1)
        XCTAssertTrue(signer.notices.first?.detail.contains("EXAMPLE001 →") == true)
        let saved = try JSONEncoder().encode(signer)
        XCTAssertFalse(String(decoding: saved, as: UTF8.self).contains(root.lastPathComponent))
        let restored = try IntegrityHistory.load(saved)
        let gap = try update(restored, root, status: .unavailable)
        XCTAssertEqual(gap.unavailable, 1)
        XCTAssertEqual(gap.notices.count, 1)
        let invalid = try update(gap, root, status: .invalid, full: false)
        XCTAssertEqual(invalid.unavailable, 0)
        XCTAssertTrue(invalid.notices.first?.detail.contains("failed validation") == true)
        XCTAssertEqual(try update(invalid, root, status: .invalid).notices.count, 2)
        XCTAssertThrowsError(try IntegrityHistory.load(Data("invalid".utf8)))
        XCTAssertEqual(HealthDestination(notification: "diskcove.integrity", incident: nil), .integrity)
    }

    func testHealthUsesActualSignatureResultsAndNewerEvidenceOnlyWhenEnabled() throws {
        let root = try fixture()
        try install(root)
        let verified = try AppIntegrity { IntegrityRow(app: $0, status: .verified) }.scan(inventory(root))
        let invalid = try update(.init(), root, status: .invalid)
        XCTAssertEqual(invalid.signatures?.invalid, 1)
        XCTAssertEqual(invalid.signatures?.untrusted, 0)
        let restored = try IntegrityHistory.load(JSONEncoder().encode(invalid))
        let quiet = try update(restored, root, full: false)
        XCTAssertEqual(quiet.checked, 0)
        let date = try XCTUnwrap(invalid.date)
        let now = date + 60
        func health(_ history: IntegrityHistory, manual: IntegrityReport? = nil, enabled: Bool = true) -> MacHealth.Item {
            MacHealth.signatures(report: manual, monitoring: enabled, history: history,
                                 manualEnabled: false, at: now)
        }
        XCTAssertEqual(health(quiet).state, .review)
        XCTAssertEqual(health(quiet).observed, date)
        XCTAssertEqual(health(quiet, enabled: false).state, .off)
        let older = IntegrityReport(rows: verified.rows, skipped: 0, date: date - 1)
        let newer = IntegrityReport(rows: verified.rows, skipped: 0, date: date + 1)
        XCTAssertEqual(health(quiet, manual: older).state, .review)
        XCTAssertEqual(health(quiet, manual: newer).state, .measured)
        XCTAssertEqual(health(quiet, manual: older, enabled: false).state, .measured)
        let untrusted = try update(.init(), root, status: .untrusted)
        XCTAssertEqual(untrusted.signatures?.untrusted, 1)
        XCTAssertEqual(health(untrusted, manual: older).state, .review)
        let local = try update(.init(), root, status: .adHoc)
        XCTAssertEqual(health(local).state, .partial)
        XCTAssertEqual(health(local, manual: older).state, .partial)
        XCTAssertEqual(health(try update(invalid, root, status: .unavailable)).state, .partial)
    }

    func testIntegrityMonitorFirstSeenAndNewHelpersWithIgnoreAndGapHandling() throws {
        let root = try fixture()
        let app = try install(root)
        let initial = try update(.init(), root)
        let folder = app.appending(path: "Contents/Library/LaunchAgents")
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("fixture".utf8).write(to: folder.appending(path: "Example.plist"))
        try install(root, id: "org.example.Other")
        let ignored = try install(root, id: "org.example.Ignored")
        let rules = IgnoreList(paths: [ignored.path])
        let edited = try update(initial, root, ignoring: rules, full: false)
        XCTAssertEqual(edited.notices.count, 2)
        XCTAssertTrue(edited.notices.contains { $0.detail.contains("Example.plist") })
        XCTAssertTrue(edited.notices.contains { $0.app == "org.example.Other" })
        let malformed = root.appending(path: "Apps/Gap.app")
        try fm.createDirectory(at: malformed, withIntermediateDirectories: true)
        let gap = try update(edited, root, ignoring: rules)
        XCTAssertTrue(gap.incompleteHelpers)
        XCTAssertGreaterThan(gap.unavailable, 0)
        XCTAssertEqual(gap.notices.count, 2)
        try fm.removeItem(at: malformed)
        let restored = try update(gap, root, ignoring: rules)
        XCTAssertFalse(restored.incompleteHelpers)
        XCTAssertEqual(restored.notices.count, 2)
    }

    func testIntegrityComparisonNeverKeepsStandaloneOrIgnoredLaunchJobs() throws {
        let root = try fixture()
        let app = try install(root)
        let agents = root.appending(path: "Library/LaunchAgents")
        try fm.createDirectory(at: agents, withIntermediateDirectories: true)
        let program = app.appending(path: "Contents/MacOS/Example")
        func job(_ label: String, _ target: URL, secret: String) throws -> URL {
            let url = agents.appending(path: label + ".plist")
            let fields: [String: Any] = ["Label": label, "ProgramArguments": [target.path, secret], "StartInterval": 300]
            try PropertyListSerialization.data(fromPropertyList: fields, format: .binary, options: 0).write(to: url)
            return url
        }
        let owned = try job("example.owned", program, secret: "owned-argument")
        let ignored = try job("example.ignored", program, secret: "ignored-argument")
        let standalone = try job("example.standalone", URL(fileURLWithPath: "/usr/bin/true"), secret: "standalone-argument")
        let startup = StartupItems(home: root, library: root.appending(path: "Shared")) { _ in "disabled services = {\n}" }
        let rules = IgnoreList(paths: [ignored.path])
        let manual = try BackgroundItems(startup: startup, applications: inventory(root), ignoring: rules)
        let keys = Dictionary(uniqueKeysWithValues: manual.launch.items.map { ($0.url, $0.pathKey) })
        let ownedKey = try XCTUnwrap(keys[owned])
        let saved = try XCTUnwrap(manual.baseline())
        let raw = try JSONEncoder().encode(saved)
        let snapshot = try XCTUnwrap(JSONSerialization.jsonObject(with: raw) as? [String: Any])
        let manualJobs = try XCTUnwrap(snapshot["targets"] as? [String: String])
        XCTAssertEqual(Set(manualJobs.keys), Set(keys.values))
        XCTAssertNotNil(keys[standalone])
        XCTAssertNotNil(keys[ignored])
        func check(_ value: IntegrityHistory) throws {
            let data = try JSONEncoder().encode(value)
            let encoded = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            let helpers = try XCTUnwrap(encoded["helpers"] as? [String: Any])
            for field in ["targets", "facts"] {
                let jobs = try XCTUnwrap(helpers[field] as? [String: Any])
                XCTAssertEqual(Array(jobs.keys), [ownedKey])
            }
            XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("-argument"))
        }
        try check(update(.init(), root, ignoring: rules))
        let earlier = try update(.init(), root)
        try Data("incomplete".utf8).write(to: agents.appending(path: "bad.plist"))
        let partial = try update(earlier, root, ignoring: rules)
        XCTAssertTrue(partial.incompleteHelpers)
        try check(partial)
    }

    func testNativeWatchRechecksChangesInsideDisposableAppWithoutEngine() throws {
        let root = try fixture()
        let app = try install(root)
        try fm.createDirectory(at: root.appending(path: "Applications"), withIntermediateDirectories: true)
        let observed = expectation(description: "Received app change")
        observed.assertForOverFulfill = false
        let watch = try XCTUnwrap(MalwareWatch(applications: inventory(root)) { batch in
            if batch.contains(app) { observed.fulfill() }
        })
        try withExtendedLifetime(watch) {
            try Data("harmless".utf8).write(to: app.appending(path: "Contents/sample.txt"))
            wait(for: [observed], timeout: 8)
        }
    }

    func testCancellationDuringLastCheckDoesNotReturnAReport() async throws {
        let root = try fixture()
        try install(root)
        let apps = inventory(root)
        let job = Task {
            try AppIntegrity { app in
                withUnsafeCurrentTask { $0?.cancel() }
                return IntegrityRow(app: app, status: .verified)
            }.scan(apps)
        }
        do { _ = try await job.value; XCTFail("Expected cancellation") }
        catch is CancellationError {}
    }
}

extension AppIntegrityTests {
    func testBackgroundProtectionDailyIntegrityUsesAppBaselineWithoutClamAV() throws {
        let root = try fixture()
        try install(root)
        try fm.createDirectory(at: root.appending(path: "Library/Application Support"), withIntermediateDirectories: true)
        let baseline = try update(.init(), root)
        let preferences: [String: Any] = ["monitorIntegrity": true,
                                          "integrityHistory": try JSONEncoder().encode(baseline)]
        let helper = BackgroundProtection(home: root)
        try helper.setMode(.enabled)
        let now = Date.now
        var passes = 0
        func pass(_ date: Date, team: String) throws {
            try helper.check(preferences: preferences, now: date, freeBytes: 50_000_000_000,
                             thermal: .nominal, scanner: MalwareScanner(home: root, bin: root)) { history, rules in
                passes += 1
                return try self.update(history, root, team: team, ignoring: rules)
            }
        }
        try pass(now, team: "EXAMPLE002")
        let result = try XCTUnwrap(helper.status)
        XCTAssertEqual(result.integrityChecked, 1)
        XCTAssertEqual(result.integrityChanges, 1)
        XCTAssertEqual(result.lastIntegrityChange, now)
        XCTAssertFalse(result.engineUnavailable)
        XCTAssertEqual(result.flagged, 0)
        try pass(now + 900, team: "EXAMPLE001")
        XCTAssertEqual(passes, 1)
        try pass(now + 86_401, team: "EXAMPLE001")
        XCTAssertEqual(passes, 2)
        XCTAssertEqual(helper.status?.integrityChanges, 1)
        try helper.acknowledge()
        XCTAssertEqual(helper.status?.integrityChanges, 0)
        XCTAssertNil(helper.status?.lastIntegrityChange)
    }
}
