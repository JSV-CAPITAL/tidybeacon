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

    private func homeWithApp(executable: URL? = nil) throws -> URL {
        let home = try fixture()
        let support = home.appending(path: "Library/Application Support", directoryHint: .isDirectory)
        try fm.createDirectory(at: support, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try marker.write(to: support.appending(path: "unrelated"))
        try bundle(in: home.appending(path: "Applications"), build: 29, executable: executable)
        return home
    }

    // Only the private probes below are ever launched. Other cases use an inert stand-in.
    @discardableResult
    private func bundle(in folder: URL, build: Int, id: String = "org.diskcove.app", executable: URL? = nil) throws -> URL {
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
        try fm.copyItem(at: executable ?? URL(filePath: "/usr/bin/true"), to: contents.appending(path: "MacOS/TidyBeacon"))
        try PublisherUpdate.run("/usr/bin/codesign", ["--force", "--identifier", id, "--sign", "-", "--timestamp=none", app.path])
        return app
    }

    private func zip(in home: URL, id: String = "org.diskcove.app", damaged: Bool = false, executable: URL? = nil) throws -> Data {
        let folder = home.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        let app = try bundle(in: folder, build: 30, id: id, executable: executable)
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

    // These are command-line processes with a hard stop. No Launch Services registration,
    // user preferences or production update keys are involved.
    private func run(_ executable: URL, arguments: [String] = [], home: URL) throws -> Int32 {
        let task = Process()
        task.executableURL = executable
        task.currentDirectoryURL = home
        task.arguments = arguments
        task.environment = ["PATH": "/usr/bin:/bin", "HOME": home.path, "CFFIXED_USER_HOME": home.path,
                            "TMPDIR": home.path, "TIDYBEACON_LAUNCH": UUID().uuidString]
        task.standardInput = FileHandle.nullDevice
        task.standardOutput = FileHandle.nullDevice
        try task.run()
        task.waitUntilExit()
        return task.terminationStatus
    }

    private func pendingUpdate() throws -> URL {
        let work = try fixture()
        let source = work.appending(path: "probe.c")
        try Data(#"""
        #include <errno.h>
        #include <fcntl.h>
        #include <stdio.h>
        #include <stdlib.h>
        #include <sys/file.h>
        #include <unistd.h>

        int main(void) {
            alarm(10);
            const char *home = getenv("HOME"), *token = getenv("TIDYBEACON_LAUNCH");
            if (!home || !token || chdir(home) || access("fixture", F_OK)) return 64;
            if (!access("worker", F_OK)) {
                printf("ARMED %s\n", token);
                fflush(stdout);
                return getchar() == 1 ? 0 : 69;
            }
            int lock = open("Library/Application Support/org.diskcove.app.instance.lock",
                            O_CREAT | O_RDWR | O_NOFOLLOW_ANY, 0600);
            if (lock < 0) return 65;
            if (flock(lock, LOCK_EX | LOCK_NB)) return errno == EWOULDBLOCK ? 75 : 66;
            int note = open(BUILD == 30 ? "started-30" : "started-29", O_CREAT | O_EXCL | O_WRONLY, 0600);
            if (note < 0) return 67;
            close(note);
            if ((BUILD == 30 && !access("fail", F_OK)) || !access("fail-all", F_OK)) return 68;
            if (access("hang", F_OK)) {
                if (!access("stale-token", F_OK)) token = "stale";
                printf("READY %s %d\n", token, BUILD);
                fflush(stdout);
                if (BUILD == 30 && !access("early-exit", F_OK)) { usleep(150000); return 70; }
            }
            while (access("stop", F_OK)) usleep(10000);
            return 0;
        }
        """#.utf8).write(to: source)

        func compile(_ build: Int) throws -> URL {
            let binary = work.appending(path: "probe-\(build)")
            let args = ["-arch", "arm64", "-arch", "x86_64", "-mmacosx-version-min=14.0",
                        "-DBUILD=\(build)", source.path, "-o", binary.path]
            let status = try run(URL(filePath: "/usr/bin/clang"), arguments: args, home: work)
            return try XCTUnwrap(status == 0 ? binary : nil, "Could not build disposable launcher")
        }
        let home = try homeWithApp(executable: compile(29))
        try marker.write(to: home.appending(path: "fixture"))
        let archive = try zip(in: home, executable: compile(30))
        try engine(home).install(manifest: manifest(for: archive), archive: archive)
        XCTAssertTrue(try engine(home).pendingLaunch)
        return home
    }

    private func lockURL(_ home: URL) -> URL {
        home.appending(path: "Library/Application Support/org.diskcove.app.instance.lock")
    }

    private func savedBundle(_ engine: BeaconUpdate) throws -> URL {
        let slots = try fm.contentsOfDirectory(at: engine.backups, includingPropertiesForKeys: nil)
        let slot = try XCTUnwrap(slots.first { UUID(uuidString: $0.lastPathComponent) != nil })
        return slot.appending(path: "TidyBeacon.app", directoryHint: .isDirectory)
    }

    private func stopProbe(_ home: URL) {
        do {
            try marker.write(to: home.appending(path: "stop"))
            for _ in 0..<150 {
                if try InstanceLock(at: lockURL(home)) != nil { return }
                Thread.sleep(forTimeInterval: 0.02)
            }
            XCTFail("Fixture did not release its lock")
        } catch { XCTFail(error.localizedDescription) }
    }

    func testApprovedLaunchConfirmsActualBuildAndExcludesSecondProcess() throws {
        let home = try pendingUpdate()
        defer { stopProbe(home) }
        XCTAssertEqual(try engine(home).completeLaunch(timeout: 3), .ready)
        XCTAssertTrue(fm.fileExists(atPath: home.appending(path: "started-30").path))
        XCTAssertNil(try InstanceLock(at: lockURL(home)))
        let duplicate = home.appending(path: "Applications/TidyBeacon.app/Contents/MacOS/TidyBeacon")
        XCTAssertEqual(try run(duplicate, home: home), 75)
        XCTAssertFalse(try engine(home).pendingLaunch)
        try assertInstalled(home, build: 30)
        stopProbe(home)
        XCTAssertThrowsError(try engine(home).completeLaunch(timeout: 3))
    }

    func testFailedStartupVerifiesAndLaunchesPreviousCopy() throws {
        let home = try pendingUpdate()
        defer { stopProbe(home) }
        try marker.write(to: home.appending(path: "fail"))
        XCTAssertEqual(try engine(home).completeLaunch(timeout: 3), .restored)
        for build in [30, 29] {
            XCTAssertTrue(fm.fileExists(atPath: home.appending(path: "started-\(build)").path))
        }
        XCTAssertNil(try InstanceLock(at: lockURL(home)))
        try assertInstalled(home, build: 29)
        XCTAssertFalse(try engine(home).pendingLaunch)
        XCTAssertNil(try engine(home).rollbackVersion())
        let history = try engine(home).history
        XCTAssertEqual(history.first?.build, 29)
        XCTAssertEqual(history.filter { $0.outcome == "Startup failed" }.map(\.build), [30])
    }

    func testInterruptedExchangeWithLiveOwnerWaitsForNormalLaunch() throws {
        let home = try pendingUpdate()
        defer { stopProbe(home) }
        let owner = try XCTUnwrap(InstanceLock(at: lockURL(home)))
        try withExtendedLifetime(owner) {
            XCTAssertEqual(try engine(home).completeLaunch(timeout: 3), .busy)
            XCTAssertFalse(fm.fileExists(atPath: home.appending(path: "started-30").path))
            XCTAssertTrue(try engine(home).pendingLaunch)
            try engine(home).acknowledgeLaunch()
            XCTAssertFalse(try engine(home).pendingLaunch)
        }
        try assertInstalled(home, build: 30)
    }

    func testLiveStartupTimeoutNeverSwapsOrTerminatesRunningCopy() throws {
        let home = try pendingUpdate()
        defer { stopProbe(home) }
        try marker.write(to: home.appending(path: "hang"))
        XCTAssertEqual(try engine(home).completeLaunch(timeout: 1), .unconfirmed)
        XCTAssertNil(try InstanceLock(at: lockURL(home)))
        XCTAssertTrue(try engine(home).pendingLaunch)
        XCTAssertFalse(fm.fileExists(atPath: home.appending(path: "started-29").path))
        try assertInstalled(home, build: 30)
    }

    func testStaleLaunchTokenCannotConfirmReadiness() throws {
        let home = try pendingUpdate()
        defer { stopProbe(home) }
        try marker.write(to: home.appending(path: "stale-token"))
        XCTAssertEqual(try engine(home).completeLaunch(timeout: 3), .unconfirmed)
        XCTAssertTrue(try engine(home).pendingLaunch)
        XCTAssertNil(try InstanceLock(at: lockURL(home)))
        try assertInstalled(home, build: 30)
    }

    func testOnlyMatchingWorkerGetsAuthorization() throws {
        let home = try pendingUpdate()
        try marker.write(to: home.appending(path: "worker"))
        let slot = UUID()
        for token in [UUID(), slot] {
            let worker = Process()
            worker.executableURL = try savedBundle(engine(home)).appending(path: "Contents/MacOS/TidyBeacon")
            worker.environment = ["HOME": home.path, "CFFIXED_USER_HOME": home.path, "TMPDIR": home.path,
                                  "TIDYBEACON_LAUNCH": token.uuidString]
            if token == slot { try BeaconUpdate.authorize(worker, slot: slot) }
            else { XCTAssertThrowsError(try BeaconUpdate.authorize(worker, slot: slot)) }
            worker.waitUntilExit()
            XCTAssertEqual(worker.terminationStatus, token == slot ? 0 : 69)
        }
        try assertInstalled(home, build: 30)
    }

    func testCrashImmediatelyAfterReadyDoesNotCountAsVerified() throws {
        let home = try pendingUpdate()
        defer { stopProbe(home) }
        try marker.write(to: home.appending(path: "early-exit"))
        XCTAssertEqual(try engine(home).completeLaunch(timeout: 3), .restored)
        try assertInstalled(home, build: 29)
    }

    func testManualRestoreFailureDoesNotRelaunchTheNewerVersion() throws {
        let home = try pendingUpdate()
        defer { stopProbe(home) }
        try engine(home).acknowledgeLaunch()
        try engine(home).rollback()
        try marker.write(to: home.appending(path: "fail-all"))
        XCTAssertEqual(try engine(home).completeLaunch(timeout: 3), .unconfirmed)
        XCTAssertTrue(fm.fileExists(atPath: home.appending(path: "started-29").path))
        XCTAssertFalse(fm.fileExists(atPath: home.appending(path: "started-30").path))
        try assertInstalled(home, build: 29)
    }

    func testAutomaticRecoveryRefusesDamagedBackup() throws {
        let home = try pendingUpdate()
        defer { stopProbe(home) }
        let update = try engine(home)
        let saved = try savedBundle(update).appending(path: "Contents/Resources/note.txt")
        try marker.write(to: saved)
        try marker.write(to: home.appending(path: "fail"))
        XCTAssertThrowsError(try update.completeLaunch(timeout: 3))
        XCTAssertFalse(fm.fileExists(atPath: home.appending(path: "started-29").path))
        try assertInstalled(home, build: 30)
    }

    func testInterruptionBeforeExchangeDoesNotAuthorizeLaunch() throws {
        let home = try pendingUpdate()
        defer { stopProbe(home) }
        let apps = Applications()
        let live = try XCTUnwrap(apps.inspect(home.appending(path: "Applications/TidyBeacon.app")))
        let backup = try XCTUnwrap(apps.inspect(savedBundle(engine(home))))
        // Reconstruct the moment after persisting the receipt but before exchanging the bundles.
        try PublisherUpdate.swap(live, backup) { $0.version == "0.29.0" }
        let reopened = try engine(home)
        XCTAssertFalse(try reopened.pendingLaunch)
        XCTAssertThrowsError(try reopened.completeLaunch(timeout: 3))
        XCTAssertFalse(fm.fileExists(atPath: home.appending(path: "started-29").path))
        try reopened.acknowledgeLaunch()
        XCTAssertEqual(reopened.history.first?.build, 29)
        try assertInstalled(home, build: 29)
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
        try reopened.acknowledgeLaunch()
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
        let saved = try savedBundle(reopened).appending(path: "Contents/Resources/note.txt")
        try Data("changed since review".utf8).write(to: saved)
        XCTAssertThrowsError(try reopened.rollback())
        try assertInstalled(home, build: 30)
    }
}
#endif
