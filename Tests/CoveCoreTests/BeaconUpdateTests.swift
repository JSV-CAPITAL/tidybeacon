#if DEBUG
import CryptoKit
import Foundation
import XCTest
@testable import CoveCore

final class BeaconUpdateTests: XCTestCase {
    private let fm = FileManager.default
    private let key = Curve25519.Signing.PrivateKey()
    private let feed = URL(string: "https://example.org/updates.json")!
    private let marker = Data("unrelated settings".utf8)

    private func engine(_ home: URL) throws -> BeaconUpdate {
        try BeaconUpdate(fixtureHome: home, feed: feed, publicKey: key.publicKey.rawRepresentation)
    }

    private func homeWithApp() throws -> URL {
        let home = try fixture()
        let support = home.appending(path: "Library/Application Support", directoryHint: .isDirectory)
        try fm.createDirectory(at: support, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try marker.write(to: support.appending(path: "unrelated"))
        try bundle(in: home.appending(path: "Applications"), build: 29)
        return home
    }

    // Only sign a private copy. No fixture executable is launched.
    @discardableResult
    private func bundle(in folder: URL, build: Int, id: String = "org.diskcove.app") throws -> URL {
        let app = folder.appending(path: "TidyBeacon.app", directoryHint: .isDirectory)
        let contents = app.appending(path: "Contents", directoryHint: .isDirectory)
        for name in ["MacOS", "Resources"] {
            try fm.createDirectory(at: contents.appending(path: name), withIntermediateDirectories: true,
                                   attributes: [.posixPermissions: 0o700])
        }
        let plist = [
            "CFBundleIdentifier": id, "CFBundleExecutable": "TidyBeacon", "CFBundlePackageType": "APPL",
            "CFBundleShortVersionString": "0.\(build).0", "CFBundleVersion": String(build),
            "LSMinimumSystemVersion": "14.0", "TBUpdateFeed": feed.absoluteString,
            "TBUpdateKey": key.publicKey.rawRepresentation.base64EncodedString()
        ]
        try PropertyListEncoder().encode(plist).write(to: contents.appending(path: "Info.plist"))
        try Data("sealed".utf8).write(to: contents.appending(path: "Resources/note.txt"))
        try fm.copyItem(at: URL(filePath: "/usr/bin/true"), to: contents.appending(path: "MacOS/TidyBeacon"))
        try PublisherUpdate.run("/usr/bin/codesign", ["--force", "--identifier", id, "--sign", "-", "--timestamp=none", app.path])
        return app
    }

    private func zip(in home: URL, id: String = "org.diskcove.app", damaged: Bool = false) throws -> Data {
        let folder = home.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        let app = try bundle(in: folder, build: 30, id: id)
        if damaged { try Data("tampered".utf8).write(to: app.appending(path: "Contents/Resources/note.txt")) }
        let archive = folder.appending(path: "TidyBeacon.zip")
        try PublisherUpdate.run("/usr/bin/ditto", ["-c", "-k", "--keepParent", app.path, archive.path])
        return try Data(contentsOf: archive)
    }

    private func manifest(for archive: Data) throws -> Data {
        let fields: [String: Any] = [
            "bundleID": "org.diskcove.app", "version": "0.30.0", "build": 30,
            "minimumSystem": "14.0", "notes": "Disposable update",
            "archive": "https://example.org/TidyBeacon.zip", "bytes": archive.count,
            "sha256": SHA256.hash(data: archive).map { String(format: "%02x", $0) }.joined(),
            "expires": Int(Date.now.timeIntervalSince1970) + 3_600
        ]
        let payload = try JSONSerialization.data(withJSONObject: fields)
        return try JSONEncoder().encode(["payload": payload, "signature": key.signature(for: payload)])
    }

    private func assertInstalled(_ home: URL, build: Int) throws {
        let app = home.appending(path: "Applications/TidyBeacon.app")
        let plist = try Data(contentsOf: app.appending(path: "Contents/Info.plist"))
        let fields = try PropertyListDecoder().decode([String: String].self, from: plist)
        XCTAssertEqual(fields["CFBundleIdentifier"], "org.diskcove.app")
        XCTAssertEqual(fields["CFBundleVersion"], String(build))
        XCTAssertEqual(fields["CFBundleShortVersionString"], "0.\(build).0")
        try PublisherUpdate.run("/usr/bin/codesign", ["--verify", "--strict", "--all-architectures", app.path])
        XCTAssertEqual(try Data(contentsOf: home.appending(path: "Library/Application Support/unrelated")), marker)
    }

    func testInstallPersistsOneRollbackAndRejectsReplayAcrossRestart() throws {
        let home = try homeWithApp()
        let original = try engine(home)
        let archive = try zip(in: home)
        let signed = try manifest(for: archive)
        XCTAssertNil(try original.rollbackVersion())
        try original.install(manifest: signed, archive: archive)
        try assertInstalled(home, build: 30)
        let reopened = try engine(home)
        XCTAssertEqual(try reopened.rollbackVersion(), "0.29.0")
        XCTAssertThrowsError(try reopened.install(manifest: signed, archive: archive))
        try assertInstalled(home, build: 30)
        try reopened.rollback()
        try assertInstalled(home, build: 29)
        let restored = try engine(home)
        XCTAssertNil(try restored.rollbackVersion())
        XCTAssertThrowsError(try restored.rollback())
        try assertInstalled(home, build: 29)
    }

    func testSignedMetadataCannotAuthorizeCorruptOrWrongApp() throws {
        let home = try homeWithApp()
        let update = try engine(home)
        let archive = try zip(in: home)
        let signed = try manifest(for: archive)
        XCTAssertThrowsError(try update.install(manifest: signed, archive: archive.dropLast()))
        for invalid in try [zip(in: home, id: "org.example.Other"), zip(in: home, damaged: true), Data("invalid zip".utf8)] {
            let attested = try manifest(for: invalid)
            XCTAssertThrowsError(try update.install(manifest: attested, archive: invalid))
            try assertInstalled(home, build: 29)
            XCTAssertNil(try engine(home).rollbackVersion())
        }
    }

    func testFailureAfterExchangeRestoresOriginal() throws {
        let home = try homeWithApp()
        let update = try engine(home)
        let archive = try zip(in: home)
        let signed = try manifest(for: archive)
        var sawReplacement = false
        XCTAssertThrowsError(try update.install(manifest: signed, archive: archive, confirm: { url in
            let info = try? Data(contentsOf: url.appending(path: "Contents/Info.plist"))
            let fields = info.flatMap { try? PropertyListDecoder().decode([String: String].self, from: $0) }
            sawReplacement = fields?["CFBundleVersion"] == "30"
            XCTAssertEqual(url.path, home.appending(path: "Applications/TidyBeacon.app").path)
            return false
        }))
        XCTAssertTrue(sawReplacement)
        try assertInstalled(home, build: 29)
        XCTAssertNil(try engine(home).rollbackVersion())
    }

    func testRollbackCannotOverwriteAnotherCopyAtSamePath() throws {
        let home = try homeWithApp()
        let archive = try zip(in: home)
        try engine(home).install(manifest: manifest(for: archive), archive: archive)
        let reopened = try engine(home)
        let apps = home.appending(path: "Applications")
        let active = apps.appending(path: "TidyBeacon.app")
        try fm.moveItem(at: active, to: home.appending(path: "Saved.app"))
        try bundle(in: apps, build: 30)
        let before = try XCTUnwrap(directoryInfo(active))
        XCTAssertThrowsError(try reopened.rollback())
        XCTAssertEqual(try XCTUnwrap(directoryInfo(active)).st_ino, before.st_ino)
        try assertInstalled(home, build: 30)
    }

    func testRollbackRevalidatesTheSavedSignatureAfterPreview() throws {
        let home = try homeWithApp()
        let archive = try zip(in: home)
        try engine(home).install(manifest: manifest(for: archive), archive: archive)
        let reopened = try engine(home)
        XCTAssertEqual(try reopened.rollbackVersion(), "0.29.0")
        let slots = try fm.contentsOfDirectory(at: reopened.backups, includingPropertiesForKeys: nil)
        let slot = try XCTUnwrap(slots.first { UUID(uuidString: $0.lastPathComponent) != nil })
        let saved = slot.appending(path: "TidyBeacon.app/Contents/Resources/note.txt")
        try Data("changed since review".utf8).write(to: saved)
        XCTAssertThrowsError(try reopened.rollback())
        try assertInstalled(home, build: 30)
    }
}
#endif
