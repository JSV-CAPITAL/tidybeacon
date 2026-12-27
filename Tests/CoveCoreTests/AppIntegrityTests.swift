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
