import Foundation
import XCTest
@testable import CoveCore

final class GuidedUpdatesTests: XCTestCase {
    private func row(_ apps: Applications, in root: URL, version: String, token: String = "example",
                     bundle: String = "org.example.Editor", status: CatalogMatch.Status = .newer) throws -> UpdateRow {
        let url = root.appending(path: "Editor.app", directoryHint: .isDirectory)
        let exe = url.appending(path: "Contents/MacOS/Editor")
        let fm = FileManager.default
        try fm.createDirectory(at: exe.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("example".utf8).write(to: exe)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: exe.path)
        let metadata = ["CFBundlePackageType": "APPL", "CFBundleIdentifier": bundle,
                        "CFBundleExecutable": "Editor", "CFBundleShortVersionString": version]
        try PropertyListEncoder().encode(metadata).write(to: url.appending(path: "Contents/Info.plist"))
        let app = try XCTUnwrap(apps.inspect(url))
        return UpdateRow(app: app, catalog: CatalogMatch(app: app, status: status, latest: "3.0", token: token),
                         upgrade: nil, release: nil)
    }

    func testManualTrackingRequiresSamePathIdentifierAndTargetAndNeverInstalls() throws {
        let home = try fixture()
        let root = home.appending(path: "Applications", directoryHint: .isDirectory)
        let apps = Applications(home: home, applications: root)
        let first = try row(apps, in: root, version: "1.0", token: "firefox")
        XCTAssertEqual(first.manualChannel, .publisher)
        var pending = PendingUpdates()
        pending.track(first)
        pending.track(first)
        var saved = PendingUpdates(saved: pending.saved)
        XCTAssertEqual(saved.manualCount, 1)
        XCTAssertEqual(saved.manualTarget(first), "3.0")
        XCTAssertNil(saved.recheck(UpdateCheck(rows: [first], warnings: [], date: .now, catalogFailed: false)))
        let elsewhere = try row(apps, in: home.appending(path: "Other"), version: "4.0")
        let unrelated = try row(apps, in: root, version: "3.0", bundle: "org.example.Other")
        let intermediate = try row(apps, in: root, version: "2.0")
        saved.confirmManual([elsewhere, unrelated, intermediate])
        XCTAssertEqual(saved.manualCount, 1)
        XCTAssertEqual(intermediate.manualChannel, .inApp)
        saved.confirmManual([try row(apps, in: root, version: "3.1", status: .noNewer)])
        XCTAssertNil(saved.saved)
        pending.forget(first)
        XCTAssertNil(pending.saved)
    }

    func testManualGuidanceFollowsSourceAndDoesNotOfferIncompatibleUpdates() throws {
        let home = try fixture()
        let apps = Applications(home: home, applications: home)
        var example = try row(apps, in: home, version: "1.0")
        example.brewBlock = "Pinned by Homebrew"
        XCTAssertEqual(example.manualUpdateReason, "Pinned by Homebrew")
        func store(_ minimum: String) -> UpdateRow {
            let listing = AppRelease(source: "App Store", version: "3.0", minimumSystem: minimum,
                                     destination: URL(filePath: "/"), notes: nil, notesURL: nil)
            return UpdateRow(app: example.app, catalog: nil, upgrade: nil, release: listing)
        }
        XCTAssertEqual(store("12").manualChannel, .store)
        var pending = PendingUpdates()
        pending.track(store("999"))
        XCTAssertEqual(pending.count, 0)
        pending.track(store("12"))
        XCTAssertEqual(pending.count, 1)
    }

    func testOnlyProtectedParentDirectoriesAreAllowed() throws {
        let home = try fixture()
        func allows(_ path: URL, _ uid: uid_t, _ gid: gid_t, _ mode: mode_t) -> Bool {
            PublisherUpdate.allowedParent(path, home: home, owner: uid, group: gid, mode: mode)
        }
        let local = home.appending(path: "Applications", directoryHint: .isDirectory)
        let shared = URL(filePath: "/Applications", directoryHint: .isDirectory)
        XCTAssertTrue(allows(local, getuid(), getgid(), 0o755))
        XCTAssertFalse(allows(local, getuid(), 80, 0o775))
        XCTAssertTrue(allows(shared, 0, 80, 0o775))
        XCTAssertFalse(allows(shared, getuid(), 80, 0o775))
        XCTAssertFalse(allows(shared, 0, 86, 0o775))
        XCTAssertFalse(allows(shared, 0, 80, 0o777))
        XCTAssertFalse(allows(local.appending(path: "Other"), getuid(), 80, 0o755))
    }

    func testCoverageSeparatesUnsupportedAndManualFromNoUpdate() throws {
        let home = try fixture()
        let apps = Applications(home: home, applications: home)
        let manual = try row(apps, in: home, version: "1")
        let current = try row(apps, in: home, version: "3", status: .noNewer)
        let missing = UpdateRow(app: manual.app, catalog: nil, upgrade: nil, release: nil)
        let listing = AppRelease(source: "App Store", version: "3", minimumSystem: "999",
                                 destination: URL(filePath: "/"), notes: nil, notesURL: nil)
        let blocked = UpdateRow(app: manual.app, catalog: nil, upgrade: nil, release: listing)
        let check = UpdateCheck(rows: [manual, current, missing, blocked], warnings: [], date: .now, catalogFailed: false)
        XCTAssertEqual(check.coverage, [.manual: 1, .current: 1, .unchecked: 1, .incompatible: 1])
        XCTAssertTrue(check.excluding([manual.app.bundleID.lowercased()]).coverage.isEmpty)
    }
}
