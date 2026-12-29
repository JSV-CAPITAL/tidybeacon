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
        var repairing = false
        var afterRegistration = HelperRegistration.State.pending

        func service(_ helper: BackgroundProtection) -> HelperRegistration {
            HelperRegistration(helper: helper, state: { self.state }, register: {
                self.registrations += 1
                if self.fails { throw CocoaError(.featureUnsupported) }
                self.state = self.afterRegistration
            }, unregister: {
                XCTAssertEqual(helper.mode, self.repairing ? .paused : .off)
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
    func testLaunchMonitorDoesNotRegisterOrApproveItself() async throws {
        let worker = try helper()
        let simulator = Simulator()
        let control = simulator.service(worker)
        try worker.setStartupMonitoring(true)
        XCTAssertThrowsError(try control.monitorStartupAfterQuit(true, confirmed: true))
        try worker.setMode(.enabled)
        simulator.state = .pending
        XCTAssertThrowsError(try control.monitorStartupAfterQuit(true, confirmed: true))
        simulator.state = .approved
        try control.monitorStartupAfterQuit(true, confirmed: false)
        XCTAssertEqual(try worker.startupMonitor()?.afterQuit, false)
        try control.monitorStartupAfterQuit(true, confirmed: true)
        XCTAssertEqual(try worker.startupMonitor()?.afterQuit, true)
        simulator.state = .unregistered
        try control.monitorStartupAfterQuit(false, confirmed: true)
        XCTAssertEqual(try worker.startupMonitor()?.afterQuit, false)
        XCTAssertEqual(simulator.registrations, 0)
        XCTAssertEqual(simulator.removals, 0)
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
    func testAfterQuitRefreshRequiresItsOwnConfirmationAndApproval() async throws {
        let worker = try helper()
        let simulator = Simulator()
        let control = simulator.service(worker)
        try control.enable(confirmed: true)
        XCTAssertThrowsError(try control.allowSignatureRefresh(confirmed: true))
        XCTAssertNil(worker.signatureRefresh)
        simulator.state = .approved
        try control.allowSignatureRefresh(confirmed: false)
        XCTAssertNil(worker.signatureRefresh)
        try control.allowSignatureRefresh(confirmed: true)
        try control.pause()
        XCTAssertNotNil(worker.signatureRefresh)
        simulator.state = .pending
        try control.stopSignatureRefresh()
        XCTAssertNil(worker.signatureRefresh)
        simulator.state = .approved
        XCTAssertThrowsError(try control.allowSignatureRefresh(confirmed: true))
        try control.enable(confirmed: true)
        try control.allowSignatureRefresh(confirmed: true)
        try await control.disable()
        XCTAssertNil(worker.signatureRefresh)
        XCTAssertEqual(simulator.registrations, 1)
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
        XCTAssertEqual(worker.mode, .paused)
        XCTAssertEqual(simulator.registrations, 0)
        simulator.state = .pending
        try control.enable(confirmed: true)
        do { try await control.disable(); XCTFail("Unregister should fail") } catch {}
        XCTAssertEqual(worker.mode, .off)
        XCTAssertEqual(simulator.removals, 1)
    }

    @MainActor
    func testRepairRequiresApprovalPreservesHistoryAndWaitsForNewReport() async throws {
        let home = try fixture()
        try FileManager.default.createDirectory(at: home.appending(path: "Library/Application Support"),
                                                withIntermediateDirectories: true)
        let worker = BackgroundProtection(home: home)
        let simulator = Simulator()
        simulator.repairing = true
        simulator.afterRegistration = .approved
        let control = simulator.service(worker)
        try await control.repair(confirmed: false)
        XCTAssertEqual(simulator.registrations, 0)
        try control.enable(confirmed: true)
        var box = AlertInbox()
        box.warnOnDiskLoss = true
        box.keepDiskHistory = true
        box.afterQuit = true
        try worker.saveInbox(box, replacing: nil)
        let volume = UUID()
        let date = Date.now - 3600
        func sample(_ step: Int) throws {
            try worker.check(preferences: [:], now: date + Double(step * 900),
                             freeBytes: Int64(100 - step * 5) * 1_073_741_824, volume: volume,
                             totalBytes: 500_000_000_000, thermal: .nominal,
                             scanner: MalwareScanner(home: home, bin: home.appending(path: "absent"))) { _, _ in
                XCTFail()
                return .init()
            }
        }
        try sample(0)
        try sample(1)
        let alerts = try XCTUnwrap(worker.inbox())
        XCTAssertEqual(worker.status?.compatible, true)
        try await control.repair(confirmed: false)
        XCTAssertEqual(simulator.removals, 0)
        try await control.repair(confirmed: true)
        XCTAssertEqual(worker.mode, .enabled)
        XCTAssertEqual(worker.status?.compatible, false)
        XCTAssertEqual(worker.status?.diskHistory().first?.event.status, .interrupted)
        XCTAssertEqual(try worker.inbox(), alerts)
        XCTAssertEqual(simulator.removals, 1)
        try sample(2)
        XCTAssertEqual(worker.status?.compatible, true)
        XCTAssertNil(worker.status?.disk?.warning)
        simulator.afterRegistration = .pending
        try await control.repair(confirmed: true)
        XCTAssertEqual(worker.mode, .paused)
        XCTAssertEqual(worker.status?.diskHistory().count, 1)
        simulator.state = .approved
        simulator.fails = true
        do { try await control.repair(confirmed: true); XCTFail() } catch {}
        XCTAssertEqual(worker.mode, .paused)
        XCTAssertEqual(worker.status?.diskHistory().count, 1)
        XCTAssertEqual(try worker.inbox()?.afterQuit, true)
        simulator.state = .unregistered
        do { try await control.repair(confirmed: true); XCTFail() } catch {}
        XCTAssertEqual(worker.mode, .paused)
        XCTAssertEqual(worker.status?.diskHistory().count, 1)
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
        let binary = app.appending(path: "Contents/MacOS/TidyBeaconHelper")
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
