import CryptoKit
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

    private func preparing() throws -> (Applications, InstalledApp, PublisherRecovery) {
        let home = try fixture()
        let apps = Applications(home: home, applications: home.appending(path: "Shared"))
        let parent = home.appending(path: "Applications", directoryHint: .isDirectory)
        let slot = UUID()
        let stage = parent.appending(path: ".TidyBeacon-\(slot.uuidString)", directoryHint: .isDirectory)
        for folder in [home.appending(path: "Library/Application Support"), parent, stage] {
            try fm.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }
        let old = try makeApp(parent, version: "1.0", apps: apps)
        let preparation = try PublisherRecovery.prepare(old, version: "2.0", signer: signer, slot: slot, apps: apps)
        XCTAssertThrowsError(try PublisherRecovery.prepare(old, version: "2.0", signer: signer, slot: slot, apps: apps))
        return (apps, old, preparation)
    }

    private func transaction(swapped: Bool) throws -> (Applications, PublisherRecovery) {
        let (apps, old, preparation) = try preparing()
        let new = try makeApp(XCTUnwrap(preparation.stageURL), version: "2.0", apps: apps)
        XCTAssertTrue(verify(old) && verify(new))
        XCTAssertFalse(PublisherUpdate.trusted(new, signer: signer))
        let record = try preparation.beginExchange(old, new)
        XCTAssertTrue(record.readyForExchange)
        XCTAssertThrowsError(try preparation.beginExchange(old, new))
        XCTAssertFalse(PublisherRecovery.available(for: signer, home: apps.home))
        if swapped { try PublisherUpdate.swap(old, new, verify: verify) }
        return (apps, try XCTUnwrap(PublisherRecovery.pending(for: signer, apps: apps)))
    }

    private func resolve(_ record: PublisherRecovery, restore: Bool, home: URL, running: Bool = false) throws {
        try record.resolve(restorePrevious: restore, isRunning: { _ in running }, retire: {
            try fm.moveItem(at: $0, to: home.appending(path: "Retired.app"))
        }, verify: verify, assess: { _ in })
    }

    func testPreparationRequiresFreshReviewAndAnUnchangedOriginal() throws {
        let (apps, old, start) = try preparing()
        let stage = try XCTUnwrap(start.stageURL)
        let item = try XCTUnwrap(PublisherRecovery.pending(for: signer, apps: apps))
        XCTAssertEqual(item.intendedVersion, "2.0")
        XCTAssertEqual(item.preparation, .clear)
        XCTAssertThrowsError(try resolve(item, restore: true, home: apps.home))
        XCTAssertThrowsError(try resolve(item, restore: false, home: apps.home, running: true))
        XCTAssertThrowsError(try item.resolve(restorePrevious: false, isRunning: { _ in false },
                                             retire: { _ in XCTFail() }, verify: { _ in false }, assess: { _ in }))
        let file = stage.appending(path: "unexpected")
        XCTAssertThrowsError(try item.resolve(restorePrevious: false, isRunning: { _ in false },
                                             retire: { _ in XCTFail() }, verify: verify, assess: { _ in
            try Data("keep".utf8).write(to: file)
        }))
        XCTAssertEqual(try Data(contentsOf: file), Data("keep".utf8))
        XCTAssertNil(PublisherRecovery.pending(for: signer, apps: apps)?.installedVersion)
        try fm.removeItem(at: file)
        let moved = apps.home.appending(path: "Other")
        try fm.moveItem(at: stage, to: moved)
        try fm.createDirectory(at: stage, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        XCTAssertThrowsError(try resolve(item, restore: false, home: apps.home))
        try fm.removeItem(at: stage)
        try fm.moveItem(at: moved, to: stage)
        try fm.moveItem(at: old.url, to: moved)
        _ = try makeApp(old.url.deletingLastPathComponent(), version: "1.0", apps: apps)
        XCTAssertNil(PublisherRecovery.pending(for: signer, apps: apps)?.preparation)
        XCTAssertThrowsError(try resolve(item, restore: false, home: apps.home))
        XCTAssertNotNil(directoryInfo(stage))
    }

    func testUnfinishedExtractionCannotBePromotedOrRemovedByName() throws {
        let (apps, old, start) = try preparing()
        let stage = try XCTUnwrap(start.stageURL)
        let item = try XCTUnwrap(PublisherRecovery.pending(for: signer, apps: apps))
        let wrong = try makeApp(stage, version: "3.0", apps: apps)
        XCTAssertThrowsError(try start.beginExchange(old, wrong))
        XCTAssertNil(PublisherRecovery.pending(for: signer, apps: apps)?.installedVersion)
        XCTAssertThrowsError(try resolve(item, restore: false, home: apps.home))
        XCTAssertTrue(verify(wrong))
        try fm.moveItem(at: wrong.url, to: apps.home.appending(path: "Saved.app"))
        let clear = try XCTUnwrap(PublisherRecovery.pending(for: signer, apps: apps))
        try resolve(clear, restore: false, home: apps.home)
        XCTAssertFalse(fm.fileExists(atPath: stage.path))
        XCTAssertTrue(apps.stillInstalled(old))
        XCTAssertTrue(PublisherRecovery.available(for: signer, home: apps.home))
    }

    func testDetachedImageRecoveryRejectsReplacementAndPreservesFailedRetirement() throws {
        for replace in [false, true] {
            let (apps, old, start) = try preparing()
            var journal = start
            let stage = try XCTUnwrap(journal.stageURL)
            let mounts = stage.appending(path: "volumes")
            let image = stage.appending(path: "release.dmg")
            try fm.createDirectory(at: mounts, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            let data = Data("disposable".utf8)
            try data.write(to: image)
            try fm.setAttributes([.posixPermissions: 0o400], ofItemAtPath: image.path)
            try journal.record(.init(parent: Stamp(try XCTUnwrap(directoryInfo(stage.deletingLastPathComponent()))),
                                     stage: Stamp(try XCTUnwrap(directoryInfo(stage))),
                                     container: Stamp(try XCTUnwrap(directoryInfo(mounts))),
                                     image: Stamp(try XCTUnwrap(metadata(image))), size: Int64(data.count)))
            let item = try XCTUnwrap(PublisherRecovery.pending(for: signer, apps: apps))
            XCTAssertEqual(item.preparation, .trashImage)
            XCTAssertThrowsError(try item.resolve(restorePrevious: false, isRunning: { _ in false }, retire: { _ in
                throw CocoaError(.fileWriteNoPermission)
            }, verify: verify, assess: { _ in }))
            XCTAssertEqual(try Data(contentsOf: image), data)
            if replace {
                try fm.moveItem(at: image, to: apps.home.appending(path: "saved.dmg"))
                try data.write(to: image)
                try fm.setAttributes([.posixPermissions: 0o400], ofItemAtPath: image.path)
                XCTAssertThrowsError(try resolve(item, restore: false, home: apps.home))
                XCTAssertNil(PublisherRecovery.pending(for: signer, apps: apps)?.preparation)
                XCTAssertEqual(try Data(contentsOf: image), data)
            } else {
                try resolve(item, restore: false, home: apps.home)
                XCTAssertEqual(try Data(contentsOf: apps.home.appending(path: "Retired.app")), data)
                XCTAssertTrue(PublisherRecovery.available(for: signer, home: apps.home))
                XCTAssertFalse(fm.fileExists(atPath: stage.path))
            }
            XCTAssertTrue(apps.stillInstalled(old))
        }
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

    func testDiskImageRejectsExtraInstallersAndAliases() throws {
        let root = try fixture()
        let app = root.appending(path: "Fixture.app")
        try fm.createDirectory(at: app, withIntermediateDirectories: false)
        let link = root.appending(path: "Applications")
        try fm.createSymbolicLink(atPath: link.path, withDestinationPath: "/Applications")
        XCTAssertEqual(try PublisherDiskImage.payload(at: root, appName: signer.name).path, app.path)
        for name in ["Second.app", ".Hidden.app", "Setup.pkg", "Run me"] {
            let extra = root.appending(path: name)
            try Data().write(to: extra)
            XCTAssertThrowsError(try PublisherDiskImage.payload(at: root, appName: signer.name))
            try fm.removeItem(at: extra)
        }
        try fm.removeItem(at: link)
        try fm.createSymbolicLink(at: link, withDestinationURL: app)
        XCTAssertThrowsError(try PublisherDiskImage.payload(at: root, appName: signer.name))
        try fm.removeItem(at: link)
        try fm.removeItem(at: app)
        try fm.createSymbolicLink(at: app, withDestinationURL: root)
        XCTAssertThrowsError(try PublisherDiskImage.payload(at: root, appName: signer.name))
    }

    func testUnauthenticatedImageCannotCreateFiles() throws {
        let stage = try fixture()
        XCTAssertThrowsError(try PublisherDiskImage.extract(Data("invalid".utf8), into: stage,
                                                           appName: signer.name, authentic: { _ in false }))
        XCTAssertTrue(try fm.contentsOfDirectory(atPath: stage.path).isEmpty)
    }

    // Explicit opt-in. Create and mount only a disposable fixture inside the marked run's images directory.
    func testSignedDiskImageExchangeAndRecovery() throws {
        guard let path = ProcessInfo.processInfo.environment["TIDYBEACON_TEST_IMAGES"] else {
            throw XCTSkip("Requires a disposable image directory in the active harness run.")
        }
        let images = URL(filePath: path, directoryHint: .isDirectory)
        let marker = images.deletingLastPathComponent().appending(path: ".harness-run.json")
        guard images.lastPathComponent == "images", directoryInfo(images) != nil,
              let metadata = try JSONSerialization.jsonObject(with: Data(contentsOf: marker)) as? [String: Any],
              metadata["schema"] as? String == "harness-run-v1", metadata["owner"] as? String == "codex-harness",
              metadata["runId"] as? String == images.deletingLastPathComponent().lastPathComponent
        else { return XCTFail("Missing harness marker") }
        let home = images.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try fm.createDirectory(at: home, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let apps = Applications(home: home, applications: home.appending(path: "Shared"))
        let parent = home.appending(path: "Applications", directoryHint: .isDirectory)
        let input = home.appending(path: "input")
        let slot = UUID()
        let stage = parent.appending(path: ".TidyBeacon-\(slot.uuidString)", directoryHint: .isDirectory)
        for folder in [home.appending(path: "Library/Application Support"), parent, stage, input] {
            try fm.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }
        let old = try makeApp(parent, version: "1.0", apps: apps)
        let source = try makeApp(input, version: "2.0", apps: apps)
        let raw = home.appending(path: "fixture.dmg")
        let archive = home.appending(path: "signed.dmg")
        try PublisherUpdate.run("/usr/bin/hdiutil", ["makehybrid", "-hfs", "-o", raw.path, input.path])
        try PublisherUpdate.run("/usr/bin/hdiutil", ["convert", raw.path, "-format", "UDZO", "-o", archive.path])
        let data = try Data(contentsOf: archive)
        let key = Curve25519.Signing.PrivateKey()
        let signature = try key.signature(for: data)
        let verifyImage = { (bytes: Data) in key.publicKey.isValidSignature(signature, for: bytes) }
        XCTAssertThrowsError(try PublisherDiskImage.extract(data + Data([0]), into: stage,
                                                           appName: signer.name, authentic: verifyImage))
        XCTAssertThrowsError(try PublisherDiskImage.extract(data, into: stage, appName: "Other", authentic: verifyImage))
        XCTAssertTrue(try fm.contentsOfDirectory(atPath: stage.path).isEmpty)
        var interrupted = try PublisherRecovery.prepare(old, version: "2.0", signer: signer, slot: slot, apps: apps)
        var ejected = false
        XCTAssertThrowsError(try PublisherDiskImage.extract(data, into: stage, appName: signer.name, authentic: verifyImage) { point in
            try interrupted.record(point)
            let item = try XCTUnwrap(PublisherRecovery.pending(for: signer, apps: apps))
            if !point.mounted {
                XCTAssertEqual(item.preparation, .trashImage)
                return
            }
            guard case .eject(let volume) = item.preparation else { return XCTFail("No verified volume") }
            XCTAssertTrue(fm.fileExists(atPath: volume.path))
            XCTAssertThrowsError(try resolve(item, restore: false, home: home, running: true))
            try resolve(item, restore: false, home: home)
            ejected = true
            XCTAssertThrowsError(try resolve(item, restore: false, home: home))
            XCTAssertEqual(PublisherRecovery.pending(for: signer, apps: apps)?.preparation, .trashImage)
            throw PublisherError.changed
        })
        XCTAssertTrue(ejected)
        let cleared = try XCTUnwrap(PublisherRecovery.pending(for: signer, apps: apps))
        XCTAssertEqual(cleared.preparation, .clear)
        try resolve(cleared, restore: false, home: home)
        try fm.createDirectory(at: stage, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        var preparation = try PublisherRecovery.prepare(old, version: "2.0", signer: signer, slot: slot, apps: apps)
        try PublisherDiskImage.extract(data, into: stage, appName: signer.name, authentic: verifyImage) {
            try preparation.record($0)
        }
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: stage.path), ["Fixture.app"])
        let candidate = try XCTUnwrap(apps.inspect(stage.appending(path: "Fixture.app")))
        XCTAssertTrue(verify(source) && verify(candidate))
        XCTAssertFalse(PublisherUpdate.trusted(candidate, signer: signer))
        _ = try preparation.beginExchange(old, candidate)
        XCTAssertThrowsError(try PublisherUpdate.swap(old, candidate) { _ in false }) { error in
            guard case PublisherError.rolledBack = error else { return XCTFail("Unexpected failure: \(error)") }
        }
        XCTAssertEqual(apps.inspect(old.url)?.version, "1.0")
        try PublisherUpdate.swap(XCTUnwrap(apps.inspect(old.url)), XCTUnwrap(apps.inspect(candidate.url)), verify: verify)
        let pending = try XCTUnwrap(PublisherRecovery.pending(for: signer, apps: apps))
        try resolve(pending, restore: true, home: home)
        XCTAssertEqual(apps.inspect(old.url)?.version, "1.0")
        XCTAssertEqual(apps.inspect(home.appending(path: "Retired.app"))?.version, "2.0")
        XCTAssertNil(PublisherRecovery.pending(for: signer, apps: apps))
        try fm.removeItem(at: home)
    }
}
