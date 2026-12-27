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

// Pinned from the signed stable apps. A signing key rotation requires a reviewed change here.
struct PublisherPackage: Equatable, Sendable {
    struct Signer: Equatable, Sendable {
        let bundleID: String
        let name: String
        let feed: String
        let key: String
        let team: String
    }

    static let iTerm = Signer(bundleID: "com.googlecode.iterm2", name: "iTerm", feed: "iterm2.com/appcasts/final_modern.xml",
                              key: "xdqAa0KXBPhMbUrutVTe87i6U7yWf7WKaCeRG7AAZ0w=", team: "H7V7XYVQ7D")
    static let appCleaner = Signer(bundleID: "net.freemacsoft.AppCleaner", name: "AppCleaner",
                                   feed: "freemacsoft.net/appcleaner/updates.xml",
                                   key: "O2Epgi8/fPuiTm7z9VyPvqf1vHWwiy1CisTVwEqd5EY=", team: "X85ZX835W9")
    let signer: Signer
    let build: String
    let minimumSystem: String
    let version: String
    let url: URL
    let bytes: Int64
    let signature: Data

    init?(enclosure: XMLElement, id: String, version: String, minimumSystem: String) {
        func attribute(_ name: String) -> String? {
            enclosure.attributes?.first { $0.name == name }?.stringValue
        }
        guard version.wholeMatch(of: /[0-9]+\.[0-9]+\.[0-9]+/) != nil, AppVersion(version) != nil,
              AppVersion(minimumSystem) != nil, let build = attribute("sparkle:version") else { return nil }
        let address: String
        switch id {
        case Self.iTerm.bundleID:
            signer = Self.iTerm
            let file = "iTerm2-" + version.replacingOccurrences(of: ".", with: "_") + ".zip"
            address = "https://iterm2.com/downloads/stable/" + file
            guard build == version, attribute("url") == address else { return nil }
        case Self.appCleaner.bundleID:
            signer = Self.appCleaner
            let tag = version.hasSuffix(".0") ? String(version.dropLast(2)) : version
            let file = "AppCleaner_\(tag).zip"
            // Use the author's direct mirror. The GitHub enclosure redirects to a temporary URL.
            address = "https://freemacsoft.net/downloads/" + file
            guard build.wholeMatch(of: /[1-9][0-9]{0,8}/) != nil,
                  attribute("sparkle:shortVersionString") == version,
                  attribute("url") == "https://github.com/freemacsoft/appcleaner/releases/download/\(tag)/\(file)"
            else { return nil }
        default: return nil
        }
        guard let url = URL(string: address),
              let bytes = Int64(attribute("length") ?? ""), (1...134_217_728).contains(bytes),
              let signature = Data(base64Encoded: attribute("sparkle:edSignature") ?? ""), signature.count == 64
        else { return nil }
        self.build = build
        self.minimumSystem = minimumSystem
        self.version = version
        self.url = url
        self.bytes = bytes
        self.signature = signature
    }

    func matchesReplacement(_ plist: [String: Any]) -> Bool {
        guard let versionString = plist["CFBundleShortVersionString"] as? String,
              AppVersion(versionString) == AppVersion(version),
              plist["CFBundleVersion"] as? String == build,
              let minimum = plist["LSMinimumSystemVersion"] as? String, AppRelease.supportsSystem(minimum)
        else { return false }
        if let requirements = plist["LSMinimumSystemVersionByArchitecture"] {
            guard let versions = requirements as? [String: String] else { return false }
            #if arch(arm64)
            let required = versions["arm64"]
            #else
            let required = versions["x86_64"]
            #endif
            if let required, !AppRelease.supportsSystem(required) { return false }
        }
        return true
    }

    func authentic(_ data: Data) -> Bool {
        guard data.count == bytes, let raw = Data(base64Encoded: signer.key),
              let key = try? Curve25519.Signing.PublicKey(rawRepresentation: raw) else { return false }
        return key.isValidSignature(signature, for: data)
    }

    func download() async throws -> Data {
        let catalog = AppCatalog()
        guard let feed = URL(string: "https://" + signer.feed) else { throw PublisherError.changed }
        let metadata = try await catalog.fetchRelease(feed)
        guard let release = AppRelease.publisherRelease(metadata, id: signer.bundleID), !release.requiresNewerSystem,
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
    public var downloadHost: String { package.url.host ?? "" }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.appURL == rhs.appURL && lhs.app.directoryStamp == rhs.app.directoryStamp &&
        lhs.app.plistStamp == rhs.app.plistStamp && lhs.package == rhs.package
    }

    init?(app: InstalledApp, package: PublisherPackage) {
        self.app = app
        self.package = package
        guard let installed = AppVersion(app.version), let offered = AppVersion(package.version), installed < offered,
              AppRelease.supportsSystem(package.minimumSystem), eligible() else { return nil }
    }

    private func eligible() -> Bool {
        let apps = Applications()
        let parent = apps.home.appending(path: "Applications", directoryHint: .isDirectory)
        guard app.url.path == parent.appending(path: package.signer.name + ".app").path,
              let root = directoryInfo(parent), root.st_uid == getuid(), root.st_mode & 0o022 == 0,
              apps.stillInstalled(app), (try? apps.shared(app)) == false,
              trusted(app), apps.stillInstalled(app) else { return false }
        return true
    }

    private func trusted(_ app: InstalledApp, replacement: Bool = false) -> Bool {
        let signer = package.signer
        guard app.bundleID == signer.bundleID, app.name == signer.name, app.blocked == nil,
              let info = directoryInfo(app.url), info.st_uid == getuid(), info.st_mode & 0o022 == 0,
              metadata(app.url.appending(path: "Contents/_MASReceipt")) == nil, errno == ENOENT,
              let plist = try? Applications().readPlist(app.url), plist.stamp == app.plistStamp,
              plist.dict["SUPublicEDKey"] as? String == signer.key,
              plist.dict["SUFeedURL"] as? String == "https://" + signer.feed else { return false }
        if replacement {
            guard package.matchesReplacement(plist.dict), let binary = plist.dict["CFBundleExecutable"] as? String else { return false }
            let executable = app.url.appending(path: "Contents/MacOS").appending(component: binary)
            #if arch(arm64)
            let cpu = CPU_TYPE_ARM64
            #else
            let cpu = CPU_TYPE_X86_64
            #endif
            guard let cpus = CFBundleCopyExecutableArchitecturesForURL(executable as CFURL) as? [NSNumber],
                  cpus.contains(NSNumber(value: cpu)) else { return false }
        }
        let rule = """
        anchor apple generic and identifier "\(signer.bundleID)" and certificate leaf[subject.OU] = "\(signer.team)"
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
        try await install(isRunning: isRunning) { try FileManager.default.trashItem(at: $0, resultingItemURL: nil) }
    }

    func install(isRunning: @Sendable (String) -> Bool, retire: @Sendable (URL) throws -> Void) async throws {
        try Task.checkCancellation()
        guard !isRunning(bundleID) else { throw BrewError.running }
        guard eligible() else { throw PublisherError.changed }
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
        let target = stage.appending(path: appURL.lastPathComponent, directoryHint: .isDirectory)
        guard let candidate = Applications().inspect(target), trusted(candidate, replacement: true)
        else { throw PublisherError.untrusted }
        try Self.run("/usr/sbin/spctl", ["--assess", "--type", "execute", target.path])
        try Task.checkCancellation()
        guard let current = directoryInfo(stage), TrashRecovery.sameObject(Stamp(created), current),
              current.st_mode & 0o077 == 0, eligible() else { throw PublisherError.changed }
        guard !isRunning(bundleID) else { throw BrewError.running }
        do {
            try Self.swap(app, candidate) { installed in
                trusted(installed, replacement: true)
            }
            preserve = true
            guard let old = directoryInfo(target), TrashRecovery.sameObject(app.directoryStamp, old) else {
                throw PublisherError.inspect(stage.path)
            }
            try retire(target)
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
