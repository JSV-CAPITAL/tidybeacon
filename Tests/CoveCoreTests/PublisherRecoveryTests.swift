import Foundation
import XCTest
@testable import CoveCore

final class PublisherRecoveryTests: XCTestCase {
    private let signer = PublisherPackage.Signer(bundleID: "org.example.PublisherFixture", name: "Fixture",
                                                  feed: "example.invalid/appcast", key: "fixture", team: "TEST")
    private let fm = FileManager.default

    private func makeApp(_ root: URL, version: String, apps: Applications) throws -> InstalledApp {
        let app = root.appending(path: "Fixture.app", directoryHint: .isDirectory)
        let contents = app.appending(path: "Contents")
        for name in ["MacOS", "Resources"] {
            try fm.createDirectory(at: contents.appending(path: name), withIntermediateDirectories: true,
                                   attributes: [.posixPermissions: 0o700])
        }
        let plist = [
            "CFBundleIdentifier": signer.bundleID, "CFBundleExecutable": signer.name, "CFBundlePackageType": "APPL",
            "CFBundleShortVersionString": version, "CFBundleVersion": version, "LSMinimumSystemVersion": "14.0",
            "SUFeedURL": "https://" + signer.feed, "SUPublicEDKey": signer.key
        ]
        try PropertyListEncoder().encode(plist).write(to: contents.appending(path: "Info.plist"))
        try Data("sealed".utf8).write(to: contents.appending(path: "Resources/note.txt"))
        try fm.copyItem(at: URL(filePath: "/usr/bin/true"), to: contents.appending(path: "MacOS/Fixture"))
        try PublisherUpdate.run("/usr/bin/codesign", ["--force", "--identifier", signer.bundleID, "--sign", "-",
                                                       "--timestamp=none", app.path])
        return try XCTUnwrap(apps.inspect(app))
    }

    private func verify(_ app: InstalledApp) -> Bool {
        PublisherUpdate.validSignature(app.url, rule: "identifier \"\(signer.bundleID)\"")
    }

    private func transaction(swapped: Bool) throws -> (Applications, PublisherRecovery) {
        let home = try fixture()
        let apps = Applications(home: home, applications: home.appending(path: "Shared"))
        let parent = home.appending(path: "Applications", directoryHint: .isDirectory)
        let slot = UUID()
        let stage = parent.appending(path: ".TidyBeacon-\(slot.uuidString)", directoryHint: .isDirectory)
        for folder in [home.appending(path: "Library/Application Support"), parent, stage] {
            try fm.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }
        let old = try makeApp(parent, version: "1.0", apps: apps)
        let new = try makeApp(stage, version: "2.0", apps: apps)
        XCTAssertTrue(verify(old) && verify(new))
        XCTAssertFalse(PublisherUpdate.trusted(new, signer: signer))
        _ = try PublisherRecovery.begin(old, new, signer: signer, slot: slot, apps: apps)
        XCTAssertThrowsError(try PublisherRecovery.begin(old, new, signer: signer, slot: slot, apps: apps))
        XCTAssertFalse(PublisherRecovery.available(for: signer, home: home))
        if swapped { try PublisherUpdate.swap(old, new, verify: verify) }
        return (apps, try XCTUnwrap(PublisherRecovery.pending(for: signer, apps: apps)))
    }

    private func resolve(_ record: PublisherRecovery, restore: Bool, home: URL, running: Bool = false) throws {
        try record.resolve(restorePrevious: restore, isRunning: { _ in running }, retire: {
            try fm.moveItem(at: $0, to: home.appending(path: "Retired.app"))
        }, verify: verify, assess: { _ in })
    }

    func testExplicitRecoveryBeforeAndAfterExchange() throws {
        for (swapped, restore) in [(false, false), (true, false), (true, true)] {
            let (apps, record) = try transaction(swapped: swapped)
            XCTAssertEqual(record.canRestore, swapped)
            XCTAssertEqual(record.installedVersion, swapped ? "2.0" : "1.0")
            XCTAssertEqual(record.stagedVersion, swapped ? "1.0" : "2.0")
            let live = try XCTUnwrap(record.appURL)
            XCTAssertThrowsError(try resolve(record, restore: restore, home: apps.home, running: true))
            if !swapped { XCTAssertThrowsError(try resolve(record, restore: true, home: apps.home)) }
            try resolve(record, restore: restore, home: apps.home)
            XCTAssertEqual(apps.inspect(live)?.version, swapped && !restore ? "2.0" : "1.0")
            XCTAssertEqual(apps.inspect(apps.home.appending(path: "Retired.app"))?.version,
                           swapped && !restore ? "1.0" : "2.0")
            XCTAssertTrue(PublisherRecovery.available(for: signer, home: apps.home))
            XCTAssertThrowsError(try resolve(record, restore: restore, home: apps.home))
        }
    }

    func testRetirementFailureAndInterruptedRecordClearing() throws {
        let (apps, record) = try transaction(swapped: true)
        XCTAssertThrowsError(try record.resolve(restorePrevious: true, isRunning: { _ in false }, retire: { _ in
            throw CocoaError(.fileWriteNoPermission)
        }, verify: verify, assess: { _ in }))
        let after = try XCTUnwrap(PublisherRecovery.pending(for: signer, apps: apps))
        XCTAssertEqual(after.installedVersion, "1.0")
        XCTAssertEqual(after.stagedVersion, "2.0")
        XCTAssertThrowsError(try resolve(record, restore: false, home: apps.home))
        try fm.moveItem(at: XCTUnwrap(after.stageURL).appending(path: "Fixture.app"), to: apps.home.appending(path: "Retired.app"))
        let clear = try XCTUnwrap(PublisherRecovery.pending(for: signer, apps: apps))
        XCTAssertNil(clear.stagedVersion)
        try resolve(clear, restore: false, home: apps.home)
        XCTAssertTrue(PublisherRecovery.available(for: signer, home: apps.home))
    }

    func testChangedBackupOrSignatureFailsClosed() throws {
        let (apps, record) = try transaction(swapped: true)
        let stage = try XCTUnwrap(record.stageURL)
        let backup = stage.appending(path: "Fixture.app")
        try Data("changed".utf8).write(to: backup.appending(path: "Contents/Resources/note.txt"))
        XCTAssertThrowsError(try resolve(record, restore: true, home: apps.home))
        XCTAssertThrowsError(try resolve(record, restore: false, home: apps.home))
        try fm.moveItem(at: backup, to: apps.home.appending(path: "Unrelated.app"))
        _ = try makeApp(stage, version: "1.0", apps: apps)
        XCTAssertNil(PublisherRecovery.pending(for: signer, apps: apps)?.installedVersion)
        XCTAssertThrowsError(try resolve(record, restore: true, home: apps.home))
        XCTAssertEqual(apps.inspect(try XCTUnwrap(record.appURL))?.version, "2.0")
        XCTAssertNotNil(apps.inspect(backup))
        XCTAssertFalse(PublisherRecovery.available(for: signer, home: apps.home))
    }

    func testRejectedAssessmentLinkedStageAndChangedJournalCannotAuthorizeRecovery() throws {
        let (apps, record) = try transaction(swapped: true)
        let stage = try XCTUnwrap(record.stageURL)
        XCTAssertThrowsError(try record.resolve(restorePrevious: true, isRunning: { _ in false }, retire: { _ in
            XCTFail("A rejected app must leave both copies in place.")
        }, verify: verify, assess: { _ in throw CocoaError(.fileReadNoPermission) }))
        let moved = apps.home.appending(path: "Moved")
        try fm.moveItem(at: stage, to: moved)
        try fm.createSymbolicLink(at: stage, withDestinationURL: moved)
        XCTAssertNil(PublisherRecovery.pending(for: signer, apps: apps)?.installedVersion)
        XCTAssertThrowsError(try resolve(record, restore: true, home: apps.home))
        try fm.removeItem(at: stage)
        try fm.moveItem(at: moved, to: stage)
        let file = SupportFile(home: apps.home, filename: "Publisher-\(signer.bundleID).json")
        _ = try file.write(Data("invalid".utf8), replacing: file.read().stamp)
        XCTAssertNil(PublisherRecovery.pending(for: signer, apps: apps)?.installedVersion)
        XCTAssertFalse(PublisherRecovery.available(for: signer, home: apps.home))
        XCTAssertThrowsError(try resolve(record, restore: true, home: apps.home))
        XCTAssertEqual(apps.inspect(try XCTUnwrap(record.appURL))?.version, "2.0")
        XCTAssertEqual(apps.inspect(stage.appending(path: "Fixture.app"))?.version, "1.0")
    }
}
