import CryptoKit
import Foundation

/// Only a verified manifest can create an update candidate. Keep its signed fields immutable through installation.
public struct BeaconRelease: Sendable {
    public static let maxManifestBytes = 65_536
    public static let maxArchiveBytes = 128 * 1024 * 1024

    public let version: String
    public let build: Int
    public let minimumSystem: String
    public let notes: String
    public let archive: URL
    public let bytes: Int
    public let sha256: String
    public let expires: Date

    public enum Failure: LocalizedError {
        case configuration, signature, metadata, expired, downgrade, incompatible(String), archive

        public var errorDescription: String? {
            switch self {
            case .configuration: "The TidyBeacon update source or verification key is invalid."
            case .signature: "The TidyBeacon release signature couldn’t be verified."
            case .metadata: "The TidyBeacon release information is invalid."
            case .expired: "The release is outside its validity window. Check your clock and check for updates again."
            case .downgrade: "The release version and build don’t both advance the installed copy."
            case .incompatible(let minimum): "This TidyBeacon update requires macOS \(minimum) or later."
            case .archive: "The download doesn’t match the signed release. Discard it and check again."
            }
        }
    }

    private struct Envelope: Decodable {
        let payload: Data
        let signature: Data
    }

    private struct Payload: Decodable {
        let bundleID: String
        let version: String
        let build: Int
        let minimumSystem: String
        let notes: String
        let archive: String
        let bytes: Int
        let sha256: String
        let expires: Int
    }

    private init(_ payload: Payload, archive: URL) {
        version = payload.version
        build = payload.build
        minimumSystem = payload.minimumSystem
        notes = payload.notes
        self.archive = archive
        bytes = payload.bytes
        sha256 = payload.sha256
        expires = Date(timeIntervalSince1970: TimeInterval(payload.expires))
    }

    private func checkExpiry(_ now: Date) throws {
        let remaining = expires.timeIntervalSince(now)
        guard remaining > 0, remaining <= 30 * 86_400 else { throw Failure.expired }
    }

    public func verifyArchive(_ data: Data, now: Date = .now) throws {
        try checkExpiry(now)
        guard data.count == bytes,
              SHA256.hash(data: data).map({ String(format: "%02x", $0) }).joined() == sha256
        else { throw Failure.archive }
    }

    public struct Verifier: Sendable {
        private let key: Curve25519.Signing.PublicKey
        private let host: String

        public init(publicKey: Data, origin: URL) throws {
            guard let host = Self.httpsHost(origin), publicKey.count == 32, publicKey.contains(where: { $0 != 0 }),
                  let key = try? Curve25519.Signing.PublicKey(rawRepresentation: publicKey) else { throw Failure.configuration }
            self.host = host
            self.key = key
        }

        private static func httpsHost(_ url: URL) -> String? {
            guard url.baseURL == nil, url.scheme == "https", url.port == nil || url.port == 443,
                  url.user == nil, url.password == nil, url.query == nil, url.fragment == nil,
                  let host = url.host(percentEncoded: true), host.wholeMatch(of: /[A-Za-z0-9-]+(\.[A-Za-z0-9-]+)*/) != nil
            else { return nil }
            return host.lowercased()
        }

        private static func numericVersion(_ value: String, system: Bool = false) -> AppVersion? {
            let parts = value.split(separator: ".", omittingEmptySubsequences: false)
            guard parts.count == 3 || (system && parts.count == 2),
                  parts.allSatisfy({ $0.utf8.count <= 9 && ($0 == "0" || $0.first != "0") }) else { return nil }
            return AppVersion(value)
        }

        /// Nil means the signed release exactly matches the installed version and build.
        public func verify(_ envelope: Data, installedVersion: String, installedBuild: Int,
                           systemVersion: OperatingSystemVersion = ProcessInfo.processInfo.operatingSystemVersion,
                           now: Date = .now) throws -> BeaconRelease? {
            let decoder = JSONDecoder()
            guard envelope.count <= BeaconRelease.maxManifestBytes,
                  let signed = try? decoder.decode(Envelope.self, from: envelope), signed.signature.count == 64,
                  key.isValidSignature(signed.signature, for: signed.payload) else { throw Failure.signature }
            // Authenticate the original bytes before parsing any URL or showing release notes.
            guard let item = try? decoder.decode(Payload.self, from: signed.payload),
                  item.bundleID == "org.diskcove.app", (1...999_999_999).contains(item.build),
                  installedBuild > 0, let current = Self.numericVersion(installedVersion),
                  let next = Self.numericVersion(item.version),
                  let minimum = Self.numericVersion(item.minimumSystem, system: true),
                  let floor = AppVersion("14.0"), minimum >= floor,
                  let running = AppVersion("\(systemVersion.majorVersion).\(systemVersion.minorVersion).\(systemVersion.patchVersion)"),
                  item.notes.utf8.count <= 8_192, !item.notes.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  item.notes.unicodeScalars.allSatisfy({ $0 == "\n" || !CharacterSet.controlCharacters.contains($0) }),
                  (1...BeaconRelease.maxArchiveBytes).contains(item.bytes),
                  item.sha256.wholeMatch(of: /[a-f0-9]{64}/) != nil,
                  item.archive.utf8.count <= 2_048,
                  item.archive.wholeMatch(of: #/https://[A-Za-z0-9.-]+(:443)?(/[A-Za-z0-9_-][A-Za-z0-9._-]*)+\.zip/#) != nil,
                  let archive = URL(string: item.archive, encodingInvalidCharacters: false), Self.httpsHost(archive) == host
            else { throw Failure.metadata }
            let release = BeaconRelease(item, archive: archive)
            try release.checkExpiry(now)
            guard minimum <= running else { throw Failure.incompatible(item.minimumSystem) }
            if next == current && item.build == installedBuild { return nil }
            guard next > current, item.build > installedBuild else { throw Failure.downgrade }
            return release
        }
    }
}
