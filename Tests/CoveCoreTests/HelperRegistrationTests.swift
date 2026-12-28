import Foundation
import XCTest
@testable import CoveCore

final class HelperRegistrationTests: XCTestCase {
    @MainActor
    private final class Simulator {
        var state = HelperRegistration.State.unregistered
        var registrations = 0
        var removals = 0
        var fails = false
        var afterRegistration = HelperRegistration.State.pending

        func service(_ helper: BackgroundProtection) -> HelperRegistration {
            HelperRegistration(helper: helper, state: { self.state }, register: {
                self.registrations += 1
                if self.fails { throw CocoaError(.featureUnsupported) }
                self.state = self.afterRegistration
            }, unregister: {
                XCTAssertEqual(helper.mode, .off)
                self.removals += 1
                if self.fails { throw CocoaError(.featureUnsupported) }
                self.state = .unregistered
            })
        }
    }

    private func helper() throws -> BackgroundProtection {
        let home = try fixture()
        try FileManager.default.createDirectory(at: home.appending(path: "Library/Application Support"),
                                                withIntermediateDirectories: true)
        return BackgroundProtection(home: home)
    }

    @MainActor
    func testConfirmationApprovalPauseAndDisable() async throws {
        let worker = try helper()
        let simulator = Simulator()
        let control = simulator.service(worker)
        try control.enable(confirmed: false)
        try control.pause()
        XCTAssertEqual(worker.mode, .off)
        XCTAssertEqual(simulator.registrations, 0)
        try control.enable(confirmed: true)
        XCTAssertEqual(simulator.state, .pending)
        simulator.state = .approved
        XCTAssertEqual(worker.mode, .enabled)
        try control.pause()
        XCTAssertEqual(worker.mode, .paused)
        try control.enable(confirmed: false)
        XCTAssertEqual(worker.mode, .paused)
        try control.enable(confirmed: true)
        XCTAssertEqual(worker.mode, .enabled)
        XCTAssertEqual(simulator.registrations, 1)
        try await control.disable()
        XCTAssertEqual(worker.mode, .off)
        XCTAssertEqual(simulator.removals, 1)
        XCTAssertEqual(simulator.state, .unregistered)
    }

    @MainActor
    func testMissingAgentAndRegistrationErrorsStayOff() async throws {
        let worker = try helper()
        let simulator = Simulator()
        let control = simulator.service(worker)
        simulator.state = .missing
        XCTAssertThrowsError(try control.enable(confirmed: true))
        XCTAssertEqual(simulator.registrations, 0)
        try worker.setMode(.enabled)
        simulator.state = .unregistered
        simulator.fails = true
        XCTAssertThrowsError(try control.enable(confirmed: true))
        XCTAssertEqual(worker.mode, .off)
        simulator.state = .pending
        try control.enable(confirmed: true)
        do { try await control.disable(); XCTFail("Unregister should fail") } catch {}
        XCTAssertEqual(worker.mode, .off)
        XCTAssertEqual(simulator.removals, 1)
    }

    @MainActor
    func testNewServiceMustBeConfirmedAndRecognizedAfterRegistration() async throws {
        let worker = try helper()
        let simulator = Simulator()
        let control = simulator.service(worker)
        simulator.state = .unknown
        simulator.afterRegistration = .unknown
        try control.enable(confirmed: false)
        XCTAssertEqual(simulator.registrations, 0)
        XCTAssertThrowsError(try control.enable(confirmed: true))
        XCTAssertEqual(worker.mode, .off)
        simulator.afterRegistration = .approved
        try control.enable(confirmed: true)
        XCTAssertEqual(worker.mode, .enabled)
        XCTAssertEqual(simulator.registrations, 2)
    }

    @MainActor
    func testAgentRequiresPackagedProgramAndExactManifest() async throws {
        let app = try fixture()
        let binary = app.appending(path: "Contents/Helpers/TidyBeaconHelper")
        let plist = app.appending(path: "Contents/Library/LaunchAgents/org.diskcove.app.protection.plist")
        let fm = FileManager.default
        for file in [binary, plist] {
            try fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        }
        let source = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appending(path: "Resources/org.diskcove.app.protection.plist")
        let manifest = try Data(contentsOf: source)
        try manifest.write(to: plist)
        XCTAssertFalse(HelperRegistration.bundled(in: app))
        try Data("inert".utf8).write(to: binary)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: binary.path)
        XCTAssertTrue(HelperRegistration.bundled(in: app))
        try Data(String(decoding: manifest, as: UTF8.self).replacingOccurrences(of: "--background-check", with: "--other").utf8)
            .write(to: plist)
        XCTAssertFalse(HelperRegistration.bundled(in: app))
        try manifest.write(to: plist)
        let moved = app.appending(path: "other")
        try fm.moveItem(at: binary, to: moved)
        try fm.createSymbolicLink(at: binary, withDestinationURL: moved)
        XCTAssertFalse(HelperRegistration.bundled(in: app))
    }
}
