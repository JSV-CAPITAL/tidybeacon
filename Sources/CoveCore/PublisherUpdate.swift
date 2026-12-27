import CryptoKit
import Darwin
import Foundation
import Security

extension UpdateRow {
    public var publisherUpgrade: PublisherUpdate? {
        guard available, upgrade == nil, let candidate = release?.publisherUpgrade,
              candidate.appURL == app.url, candidate.installed == app.version, candidate.bundleID == app.bundleID
        else { return nil }
        return candidate
    }
}

// Pinned to the stable iTerm2 release plist. A signing key rotation requires a reviewed change here.
struct PublisherPackage: Equatable, Sendable {
    static let bundleID = "com.googlecode.iterm2"
    static let feed = "iterm2.com/appcasts/final_modern.xml"
    static let key = "xdqAa0KXBPhMbUrutVTe87i6U7yWf7WKaCeRG7AAZ0w="
    let version: String
    let url: URL
    let bytes: Int64
    let signature: Data

    init?(enclosure: XMLElement, version: String) {
        func attribute(_ name: String) -> String? {
            enclosure.attributes?.first { $0.name == name }?.stringValue
        }
        let file = "iTerm2-" + version.replacingOccurrences(of: ".", with: "_") + ".zip"
        let address = "https://iterm2.com/downloads/stable/" + file
        guard version.wholeMatch(of: /[0-9]+\.[0-9]+\.[0-9]+/) != nil, AppVersion(version) != nil,
              attribute("sparkle:version") == version, attribute("url") == address, let url = URL(string: address),
              let bytes = Int64(attribute("length") ?? ""), (1...134_217_728).contains(bytes),
              let signature = Data(base64Encoded: attribute("sparkle:edSignature") ?? ""), signature.count == 64
        else { return nil }
        self.version = version
        self.url = url
        self.bytes = bytes
        self.signature = signature
    }

    func authentic(_ data: Data) -> Bool {
        guard data.count == bytes, let raw = Data(base64Encoded: Self.key),
              let key = try? Curve25519.Signing.PublicKey(rawRepresentation: raw) else { return false }
        return key.isValidSignature(signature, for: data)
    }

    func download() async throws -> Data {
        let catalog = AppCatalog()
        guard let feed = URL(string: "https://" + Self.feed) else { throw PublisherError.changed }
        let metadata = try await catalog.fetchRelease(feed)
        guard let release = AppRelease.publisherRelease(metadata, id: Self.bundleID), !release.requiresNewerSystem,
              release.package == self else { throw PublisherError.changed }
        let session = AppCatalog.session(timeout: 90)
        defer { session.invalidateAndCancel() }
        let (stream, response) = try await session.bytes(from: url)
        guard response.url == url, (response as? HTTPURLResponse)?.statusCode == 200,
              response.expectedContentLength == bytes else { throw PublisherError.untrusted }
        var data = Data(capacity: Int(bytes))
        for try await byte in stream {
            guard data.count < bytes else { throw PublisherError.untrusted }
            data.append(byte)
        }
        guard authentic(data) else { throw PublisherError.untrusted }
        return data
    }
}

private enum PublisherError: LocalizedError {
    case changed, untrusted, timeout, rolledBack, inspect(String)
    var errorDescription: String? {
        switch self {
        case .changed: "The app or available update changed. Check for updates again."
        case .untrusted: "The publisher archive or app failed verification. Update through the publisher."
        case .timeout: "Preparing or checking the publisher app timed out. The installed app was left in place."
        case .rolledBack: "The update could not be confirmed. The previous version was restored."
        case .inspect(let path): "Update incomplete. Inspect the installed app and \(path) in Finder before retrying."
        }
    }
}

public struct PublisherUpdate: Identifiable, Equatable, Sendable {
    private let app: InstalledApp
    private let package: PublisherPackage
    public var id: URL { app.url }
    public var appURL: URL { app.url }
    public var name: String { app.name }
    public var bundleID: String { app.bundleID }
    public var installed: String { app.version }
    public var latest: String { package.version }
    public var bytes: Int64 { package.bytes }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.appURL == rhs.appURL && lhs.app.directoryStamp == rhs.app.directoryStamp &&
        lhs.app.plistStamp == rhs.app.plistStamp && lhs.package == rhs.package
    }

    init?(app: InstalledApp, package: PublisherPackage) {
        guard let installed = AppVersion(app.version), let offered = AppVersion(package.version), installed < offered,
              Self.eligible(app) else { return nil }
        self.app = app
        self.package = package
    }

    private static func eligible(_ app: InstalledApp) -> Bool {
        let apps = Applications()
        let parent = apps.home.appending(path: "Applications", directoryHint: .isDirectory)
        guard app.url.path == parent.appending(path: "iTerm.app").path,
              let root = directoryInfo(parent), root.st_uid == getuid(), root.st_mode & 0o022 == 0,
              apps.stillInstalled(app), (try? apps.shared(app)) == false,
              trusted(app), apps.stillInstalled(app) else { return false }
        return true
    }

    private static func trusted(_ app: InstalledApp) -> Bool {
        guard app.bundleID == PublisherPackage.bundleID, app.name == "iTerm", app.blocked == nil,
              let info = directoryInfo(app.url), info.st_uid == getuid(), info.st_mode & 0o022 == 0,
              metadata(app.url.appending(path: "Contents/_MASReceipt")) == nil, errno == ENOENT,
              let plist = try? Applications().readPlist(app.url), plist.stamp == app.plistStamp,
              plist.dict["SUPublicEDKey"] as? String == PublisherPackage.key,
              plist.dict["SUFeedURL"] as? String == "https://" + PublisherPackage.feed else { return false }
        let rule = """
        anchor apple generic and identifier "com.googlecode.iterm2" and certificate leaf[subject.OU] = "H7V7XYVQ7D"
        and certificate 1[field.1.2.840.113635.100.6.2.6] exists
        and certificate leaf[field.1.2.840.113635.100.6.1.13] exists
        """
        var code: SecStaticCode?
        var requirement: SecRequirement?
        let flags = SecCSFlags(rawValue: kSecCSCheckAllArchitectures | kSecCSCheckNestedCode
            | kSecCSStrictValidate | kSecCSRestrictSymlinks)
        guard SecStaticCodeCreateWithPath(app.url as CFURL, [], &code) == errSecSuccess, let code,
              SecRequirementCreateWithString(rule as CFString, [], &requirement) == errSecSuccess, let requirement
        else { return false }
        return SecStaticCodeCheckValidity(code, flags.union(.noNetworkAccess), requirement) == errSecSuccess
    }

    public func install(isRunning: @Sendable (String) -> Bool) async throws {
        try Task.checkCancellation()
        guard !isRunning(bundleID) else { throw BrewError.running }
        guard Self.eligible(app) else { throw PublisherError.changed }
        let data = try await package.download()
        try Task.checkCancellation()
        let parent = appURL.deletingLastPathComponent()
        let stage = parent.appending(path: ".TidyBeacon-\(UUID().uuidString)", directoryHint: .isDirectory)
        guard mkdir(stage.path, 0o700) == 0, let created = directoryInfo(stage) else { throw PublisherError.changed }
        var preserve = false
        defer {
            if !preserve, let current = directoryInfo(stage), TrashRecovery.sameObject(Stamp(created), current) {
                try? FileManager.default.removeItem(at: stage)
            }
        }
        // Unlink the empty archive first so ditto receives only the bytes we authenticated.
        let archive = stage.appending(path: "release.zip")
        let fd = Darwin.open(archive.path, O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW_ANY | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw PublisherError.changed }
        let input = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? input.close() }
        guard unlink(archive.path) == 0 else { throw PublisherError.changed }
        try input.write(contentsOf: data)
        try input.seek(toOffset: 0)
        try Self.run("/usr/bin/ditto", ["-x", "-k", "-", stage.path], input: input)
        let target = stage.appending(path: "iTerm.app", directoryHint: .isDirectory)
        guard let candidate = Applications().inspect(target), candidate.version == latest, Self.trusted(candidate)
        else { throw PublisherError.untrusted }
        try Self.run("/usr/sbin/spctl", ["--assess", "--type", "execute", target.path])
        try Task.checkCancellation()
        guard let current = directoryInfo(stage), TrashRecovery.sameObject(Stamp(created), current),
              current.st_mode & 0o077 == 0, Self.eligible(app) else { throw PublisherError.changed }
        guard !isRunning(bundleID) else { throw BrewError.running }
        do {
            try Self.swap(app, candidate) { installed in
                installed.version == latest && Self.trusted(installed)
            }
            preserve = true
            guard let old = directoryInfo(target), TrashRecovery.sameObject(app.directoryStamp, old) else {
                throw PublisherError.inspect(stage.path)
            }
            try FileManager.default.trashItem(at: target, resultingItemURL: nil)
            preserve = false
        } catch PublisherError.inspect {
            preserve = true
            throw PublisherError.inspect(stage.path)
        } catch {
            if preserve { throw PublisherError.inspect(stage.path) }
            throw error
        }
    }

    static func run(_ path: String, _ arguments: [String], input: FileHandle = .nullDevice,
                    timeout: Duration = .seconds(120)) throws {
        try Task.checkCancellation()
        let task = Process()
        task.executableURL = URL(fileURLWithPath: path)
        task.arguments = arguments
        task.environment = ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin"]
        task.standardInput = input
        task.standardOutput = FileHandle.nullDevice
        task.standardError = FileHandle.nullDevice
        try task.run()
        let deadline = ContinuousClock.now + timeout
        while task.isRunning {
            if Task.isCancelled || ContinuousClock.now >= deadline {
                task.terminate()
                for _ in 0..<20 where task.isRunning { Thread.sleep(forTimeInterval: 0.05) }
                if task.isRunning { _ = kill(task.processIdentifier, SIGKILL) }
                task.waitUntilExit()
                try Task.checkCancellation()
                throw PublisherError.timeout
            }
            Thread.sleep(forTimeInterval: 0.05)
        }
        guard task.terminationReason == .exit, task.terminationStatus == 0 else { throw PublisherError.untrusted }
    }

    // Keep both bundles intact. A failed verification must never overwrite an unexpected replacement.
    static func swap(_ old: InstalledApp, _ new: InstalledApp, verify: (InstalledApp) -> Bool) throws {
        let parent = Darwin.open(old.url.deletingLastPathComponent().path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
        guard parent >= 0 else { throw PublisherError.changed }
        defer { close(parent) }
        let stage = Darwin.open(new.url.deletingLastPathComponent().path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
        guard stage >= 0 else { throw PublisherError.changed }
        defer { close(stage) }
        let name = old.url.lastPathComponent
        func matches(_ fd: Int32, _ app: InstalledApp, original: Bool = false) -> Bool {
            var info = stat()
            guard fstatat(fd, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else { return false }
            return original ? Stamp(info) == app.directoryStamp : TrashRecovery.sameObject(app.directoryStamp, info)
        }
        guard name == new.url.lastPathComponent, old.bundleID == new.bundleID,
              matches(parent, old, original: true), matches(stage, new, original: true),
              renameatx_np(parent, name, stage, name, UInt32(RENAME_SWAP)) == 0 else { throw PublisherError.changed }
        if let live = Applications().inspect(old.url), live.plistStamp == new.plistStamp, verify(live),
           matches(parent, new), matches(stage, old) { return }
        guard matches(parent, new), matches(stage, old),
              renameatx_np(parent, name, stage, name, UInt32(RENAME_SWAP)) == 0,
              matches(parent, old), matches(stage, new) else { throw PublisherError.inspect(new.url.path) }
        throw PublisherError.rolledBack
    }
}
