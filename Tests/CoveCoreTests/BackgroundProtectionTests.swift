import Foundation
import XCTest
@testable import CoveCore

final class BackgroundProtectionTests: XCTestCase {
    private func setup() throws -> URL {
        let home = try fixture()
        try FileManager.default.createDirectory(at: home.appending(path: "Library/Application Support"),
                                                withIntermediateDirectories: true)
        return home
    }

    private func check(_ home: URL, settings: [String: Any] = [:],
                       inspect: () throws -> Void = { XCTFail("Unrequested integrity check") }) throws {
        let scanner = MalwareScanner(home: home, bin: home.appending(path: ".empty"))
        try BackgroundProtection(home: home).check(preferences: settings, now: .now, freeBytes: 21_000_000_000,
                                                   thermal: .serious, scanner: scanner) { history, _ in
            try inspect()
            return history
        }
    }

    func testBackgroundProtectionOffByDefaultYieldsToAppAndOtherWorker() throws {
        let home = try setup()
        let helper = BackgroundProtection(home: home)
        let support = home.appending(path: "Library/Application Support")
        let settings = ["monitorIntegrity": true]
        XCTAssertEqual(helper.mode, .off)
        try check(home, settings: settings)
        XCTAssertNil(helper.status)
        XCTAssertFalse(helper.isChecking)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: support.path).isEmpty)

        try helper.setMode(.enabled)
        do {
            let gui = try XCTUnwrap(InstanceLock(at: support.appending(path: "org.diskcove.app.instance.lock")))
            try withExtendedLifetime(gui) { try check(home, settings: settings) }
            XCTAssertNil(helper.status)
        }
        try check(home, settings: settings) {
            XCTAssertTrue(helper.isChecking)
            try self.check(home, settings: settings)
        }
        XCTAssertFalse(helper.isChecking)
        XCTAssertNotNil(helper.status?.lastIntegrityCheck)
        // With no app baseline there is no earlier identity to compare.
        XCTAssertEqual(helper.status?.incomplete, true)
        try helper.setMode(.paused)
        let previous = helper.status?.date
        try check(home, settings: settings)
        XCTAssertEqual(helper.status?.date, previous)
        try helper.setMode(.off)
        XCTAssertNil(helper.status)
    }

    func testBackgroundProtectionStopDuringPassCannotReenableOrOverwriteUserChoice() throws {
        let home = try setup()
        let helper = BackgroundProtection(home: home)
        let settings: [String: Any] = ["monitorIntegrity": true, "malwareDownloads": true,
                                       "downloadsAnchor": Date.distantPast]
        for mode in [BackgroundProtection.Mode.paused, .off] {
            try helper.setMode(.enabled)
            XCTAssertThrowsError(try check(home, settings: settings) { try helper.setMode(mode) }) {
                XCTAssertTrue($0 is CancellationError)
            }
            XCTAssertEqual(helper.mode, mode)
            XCTAssertFalse(helper.isChecking)
            if mode == .paused {
                XCTAssertEqual(helper.status?.incomplete, true)
                XCTAssertEqual(helper.status?.watchCount, 0)
            } else { XCTAssertNil(helper.status) }
        }
    }

    func testBackgroundProtectionYieldsBetweenScopesWhenAppStarts() throws {
        let home = try setup()
        let helper = BackgroundProtection(home: home)
        try helper.setMode(.enabled)
        let settings: [String: Any] = ["monitorIntegrity": true, "malwareApps": true, "appsAnchor": Date.distantPast]
        var app: InstanceLock?
        defer { withExtendedLifetime(app) {} }
        XCTAssertThrowsError(try check(home, settings: settings) {
            app = try XCTUnwrap(InstanceLock(at: home.appending(path: "Library/Application Support/org.diskcove.app.instance.lock")))
        }) { XCTAssertTrue($0 is CancellationError) }
        XCTAssertFalse(helper.isChecking)
        XCTAssertEqual(helper.status?.incomplete, true)
        XCTAssertEqual(helper.status?.engineUnavailable, false)
        XCTAssertEqual(helper.status?.watchCount, 0)
    }

    func testBackgroundProtectionHealthUsesThresholdAndNoScannerWithoutOptIn() throws {
        let home = try setup()
        let helper = BackgroundProtection(home: home)
        try helper.setMode(.enabled)
        try check(home, settings: ["healthStorageGB": 30, "careMalware": true])
        let health = try XCTUnwrap(helper.status)
        XCTAssertTrue(health.lowSpace)
        XCTAssertTrue(health.thermalWarning)
        XCTAssertFalse(health.engineUnavailable)
        XCTAssertFalse(health.incomplete)
        XCTAssertNil(health.lastQuickScan)
        XCTAssertNil(health.lastIntegrityCheck)
        try check(home, settings: ["healthStorageGB": 10, "malwareDownloads": true,
                                   "downloadsAnchor": Date.distantPast])
        let missing = try XCTUnwrap(helper.status)
        XCTAssertFalse(missing.lowSpace)
        XCTAssertTrue(missing.engineUnavailable)
        XCTAssertTrue(missing.incomplete)
        XCTAssertEqual(missing.watchCount, 1)
        try check(home, settings: ["ignoredPaths": 3, "monitorIntegrity": true])
        XCTAssertEqual(helper.status?.incomplete, true)
    }

    func testBackgroundProtectionCorruptOrLinkedStateFailsClosed() throws {
        let home = try setup()
        let helper = BackgroundProtection(home: home)
        let url = home.appending(path: "Library/Application Support/DiskCove/BackgroundProtection.json")
        try helper.setMode(.enabled)
        let other = home.appending(path: "untouched")
        try FileManager.default.moveItem(at: url, to: other)
        let original = try Data(contentsOf: other)
        try FileManager.default.createSymbolicLink(at: url, withDestinationURL: other)
        XCTAssertEqual(helper.mode, .off)
        XCTAssertThrowsError(try helper.setMode(.enabled))
        XCTAssertEqual(try Data(contentsOf: other), original)
        try FileManager.default.removeItem(at: url)
        try Data("invalid".utf8).write(to: url)
        XCTAssertEqual(helper.mode, .off)
        try check(home, settings: ["monitorIntegrity": true])
        XCTAssertNil(helper.status)
    }
}
