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
