import CryptoKit
import Foundation
import XCTest
@testable import CoveCore

final class BeaconReleaseTests: XCTestCase {
    private let key = Curve25519.Signing.PrivateKey()
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private let archive = Data("fixture".utf8)

    private func verifier(_ origin: String = "https://example.org") throws -> BeaconRelease.Verifier {
        try BeaconRelease.Verifier(publicKey: key.publicKey.rawRepresentation, origin: XCTUnwrap(URL(string: origin)))
    }

    private func manifest(_ changes: [String: Any] = [:]) throws -> Data {
        var fields: [String: Any] = [
            "bundleID": "org.diskcove.app", "version": "0.30.0", "build": 30,
            "minimumSystem": "14.0", "notes": "New release\nBug fixes",
            "archive": "https://example.org/TidyBeacon.zip", "bytes": archive.count,
            "sha256": SHA256.hash(data: archive).map { String(format: "%02x", $0) }.joined(),
            "expires": Int(now.timeIntervalSince1970) + 3_600
        ]
        fields.merge(changes) { _, new in new }
        let payload = try JSONSerialization.data(withJSONObject: fields, options: .prettyPrinted)
        let signature = try key.signature(for: payload)
        return try JSONEncoder().encode(["payload": payload, "signature": signature])
    }

    private func check(_ envelope: Data, version: String = "0.29.0", build: Int = 29) throws -> BeaconRelease? {
        try verifier().verify(envelope, installedVersion: version, installedBuild: build,
                              systemVersion: .init(majorVersion: 14, minorVersion: 1, patchVersion: 2), now: now)
    }

    func testSignedArchiveBindsIdentitySizeDigestAndExpiry() throws {
        let update = try XCTUnwrap(check(manifest()))
        XCTAssertEqual(update.version, "0.30.0")
        XCTAssertEqual(update.build, 30)
        XCTAssertEqual(update.archive.absoluteString, "https://example.org/TidyBeacon.zip")
        XCTAssertEqual(update.notes, "New release\nBug fixes")
        try update.verifyArchive(archive, now: now)
        XCTAssertThrowsError(try update.verifyArchive(archive.dropLast(), now: now))
        XCTAssertThrowsError(try update.verifyArchive(Data("altered".utf8), now: now))
        XCTAssertThrowsError(try update.verifyArchive(archive, now: update.expires))
        XCTAssertThrowsError(try check(manifest(["expires": Int(now.timeIntervalSince1970)])))
        XCTAssertThrowsError(try check(manifest(["expires": Int(now.timeIntervalSince1970) + 31 * 86_400])))
    }

    // Release preparation runs this again on the exact ZIP. The private key never leaves this test.
    func testCandidateManifestAgainstArchive() throws {
        let path = ProcessInfo.processInfo.environment["TIDYBEACON_CANDIDATE_ZIP"]
        let data = try path.map { try Data(contentsOf: URL(filePath: $0), options: .mappedIfSafe) } ?? archive
        let plist = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appending(path: "Resources/Info.plist")
        let fields = try XCTUnwrap(PropertyListSerialization.propertyList(
            from: Data(contentsOf: plist), format: nil) as? [String: Any])
        let build = try XCTUnwrap((fields["CFBundleVersion"] as? String).flatMap(Int.init))
        let version = try XCTUnwrap(fields["CFBundleShortVersionString"] as? String)
        let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        let envelope = try manifest([
            "bundleID": try XCTUnwrap(fields["CFBundleIdentifier"]), "version": version, "build": build,
            "minimumSystem": try XCTUnwrap(fields["LSMinimumSystemVersion"]), "bytes": data.count, "sha256": digest
        ])
        let release = try XCTUnwrap(check(envelope, version: "0.0.0", build: 1))
        try release.verifyArchive(data, now: now)
        XCTAssertNil(try check(envelope, version: version, build: build))
        var changed = data
        changed[0] ^= 1
        XCTAssertThrowsError(try release.verifyArchive(changed, now: now))
        if path != nil { print("Verified offline candidate \(version) build \(build) SHA-256 \(digest)") }
    }

    func testRejectsUntrustedKeysModifiedPayloadAndOversizedEnvelopes() throws {
        let origin = try XCTUnwrap(URL(string: "https://example.org"))
        XCTAssertThrowsError(try BeaconRelease.Verifier(publicKey: Data(), origin: origin))
        XCTAssertThrowsError(try BeaconRelease.Verifier(publicKey: Data(repeating: 0, count: 32), origin: origin))
        let other = try BeaconRelease.Verifier(publicKey: Curve25519.Signing.PrivateKey().publicKey.rawRepresentation,
                                                origin: origin)
        let signed = try manifest()
        XCTAssertThrowsError(try other.verify(signed, installedVersion: "0.29.0", installedBuild: 29, now: now))
        var tampered = try JSONDecoder().decode([String: Data].self, from: signed)
        tampered["payload"]?.append(32)
        XCTAssertThrowsError(try check(JSONEncoder().encode(tampered)))
        XCTAssertThrowsError(try check(signed + Data(repeating: 32, count: BeaconRelease.maxManifestBytes)))
        XCTAssertThrowsError(try check(Data("{}".utf8)))
    }

    func testCurrentIsDistinctFromDowngradesOrIncompatibleReleases() throws {
        let signed = try manifest()
        XCTAssertNil(try check(signed, version: "0.30.0", build: 30))
        XCTAssertThrowsError(try check(signed, version: "0.30.0"))
        XCTAssertThrowsError(try check(signed, version: "0.31.0"))
        XCTAssertThrowsError(try check(signed, build: 30))
        XCTAssertThrowsError(try check(signed, build: 31))
        XCTAssertThrowsError(try check(signed, version: "unknown"))
        XCTAssertThrowsError(try check(signed, build: 0))
        XCTAssertNotNil(try check(manifest(["minimumSystem": "14.1.2"])))
        XCTAssertThrowsError(try check(manifest(["minimumSystem": "14.1.3"]))) { error in
            guard case BeaconRelease.Failure.incompatible("14.1.3") = error else { return XCTFail("Unexpected error") }
        }
    }

    func testSignedFieldsStillRequireStrictValidation() throws {
        let invalid: [[String: Any]] = [
            ["bundleID": "org.example.App"], ["version": "0.031.0"], ["version": "0.30.0-beta"],
            ["version": "0.30"], ["build": 0], ["minimumSystem": "unknown"], ["minimumSystem": "0.0"],
            ["bytes": -1], ["bytes": 0], ["bytes": BeaconRelease.maxArchiveBytes + 1], ["sha256": "xyz"],
            ["notes": " \n "], ["notes": "Head\u{0}Tail"], ["notes": String(repeating: "A", count: 8193)]
        ]
        for fields in invalid {
            let envelope = try manifest(fields)
            XCTAssertThrowsError(try check(envelope), "Invalid \(fields.keys)")
        }
    }

    func testArchiveCannotChangeOriginOrUseAmbiguousPaths() throws {
        for invalid in ["http://example.org", "https://user@example.org", "https://example.org:8443"] {
            XCTAssertThrowsError(try verifier(invalid))
        }
        for url in ["http://example.org/a.zip", "https://example.org.evil.test/a.zip",
                    "https://example.org@evil.test/a.zip", "https://user@example.org/a.zip",
                    "https://example.org:8443/a.zip", "https://example.org/a.zip?query", "https://example.org/a.zip#frag",
                    "https://example.org/../a.zip", "https://example.org/%2E%2E/a.zip", "https://example.org/app.dmg"] {
            XCTAssertThrowsError(try check(manifest(["archive": url])), url)
        }
        let valid = try manifest(["archive": "https://example.org:443/releases/TidyBeacon-0.30.0.zip"])
        let pinned = try verifier("https://example.org/updates.json")
        XCTAssertNotNil(try pinned.verify(valid, installedVersion: "0.29.0", installedBuild: 29, now: now))
    }
}
