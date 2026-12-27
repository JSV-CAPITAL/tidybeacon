import CryptoKit
import Darwin
import Foundation
import Security

extension UpdateRow {
    public var publisherUpgrade: PublisherUpdate? {
        guard available, upgrade == nil, brewBlock == nil, let candidate = release?.publisherUpgrade,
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
    static let sloth = Signer(bundleID: "org.sveinbjorn.Sloth", name: "Sloth",
                              feed: "sveinbjorn.org/files/appcasts/SlothAppcast.xml",
                              key: "XqfjBk0i1aF2FrZQfUIcpU+h7151345+3pSN9Bs7GwI=", team: "5WX26Y89JP")
    static let latest = Signer(bundleID: "com.max-langer.Latest", name: "Latest",
                               feed: "max.codes/latest/update.xml",
                               key: "NfLJeVm80lYhhgOPJLoM6O3cND6MaNeydb5q05ML88Y=", team: "VFABJ5RE5Q")
    static let itsycal = Signer(bundleID: "com.mowglii.ItsycalApp", name: "Itsycal",
                                feed: "s3.amazonaws.com/itsycal/itsycal.xml",
                                key: "TxKIjUS10OYKgZaAQlRvDjFNEc28hG82wtRWlcNUYSc=", team: "HFT3T55WND")
    static let keyboardCleanTool = Signer(bundleID: "com.hegenberg.KeyboardCleanTool", name: "KeyboardCleanTool",
                                          feed: "updates.folivora.ai/keyboardcleantool.xml",
                                          key: "bqXqRGS3hE2phAgEmWWO6EowsrHzStORjh6MsrB8zhQ=", team: "DAFVSXZ82P")

    let signer: Signer
    let build: String
    let minimumSystem: String
    let version: String
    let url: URL
    let bytes: Int64
    let signature: Data

    init?(enclosure: XMLElement, id: String, version: String, build: String, minimumSystem: String) {
        func attribute(_ name: String) -> String? {
            enclosure.attributes?.first { $0.name == name }?.stringValue
        }
        guard version.wholeMatch(of: /[0-9]+\.[0-9]+(\.[0-9]+)?/) != nil, AppVersion(version) != nil,
              AppVersion(minimumSystem) != nil, let enclosureURL = attribute("url"),
              id == Self.iTerm.bundleID || build.wholeMatch(of: /[1-9][0-9]{0,8}/) != nil else { return nil }
        let address: String
        switch id {
        case Self.iTerm.bundleID:
            signer = Self.iTerm
            let file = "iTerm2-" + version.replacingOccurrences(of: ".", with: "_") + ".zip"
            address = "https://iterm2.com/downloads/stable/" + file
            guard version.wholeMatch(of: /[0-9]+\.[0-9]+\.[0-9]+/) != nil,
                  build == version, attribute("sparkle:version") == build else { return nil }
        case Self.appCleaner.bundleID:
            signer = Self.appCleaner
            let tag = version.hasSuffix(".0") ? String(version.dropLast(2)) : version
            let file = "AppCleaner_\(tag).zip"
            // Use the author's direct mirror. The GitHub enclosure redirects to a temporary URL.
            address = "https://freemacsoft.net/downloads/" + file
            guard version.wholeMatch(of: /[0-9]+\.[0-9]+\.[0-9]+/) != nil,
                  attribute("sparkle:version") == build, attribute("sparkle:shortVersionString") == version,
                  enclosureURL == "https://github.com/freemacsoft/appcleaner/releases/download/\(tag)/\(file)"
            else { return nil }
        case Self.sloth.bundleID:
            signer = Self.sloth
            address = "https://sveinbjorn.org/files/software/sloth/sloth-\(version).zip"
        case Self.latest.bundleID:
            signer = Self.latest
            address = "https://max.codes/latest/\(version).zip"
        case Self.itsycal.bundleID:
            signer = Self.itsycal
            address = "https://d1w6hgnrqxn8i.cloudfront.net/Itsycal-\(version).zip"
        case Self.keyboardCleanTool.bundleID:
            signer = Self.keyboardCleanTool
            guard version.wholeMatch(of: /[0-9]+\.[0-9]+/) != nil else { return nil }
            let tag = version.hasSuffix(".0") ? String(version.dropLast(2)) : "-" + version
            address = "https://folivora.ai/releases/KeyboardCleanTool\(tag).zip"
        default: return nil
        }
        guard signer == Self.appCleaner || enclosureURL == address,
              let url = URL(string: address),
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

    private init(_ app: InstalledApp, _ package: PublisherPackage) {
        self.app = app
        self.package = package
    }

    init?(app: InstalledApp, package: PublisherPackage) {
        guard let update = Self.review(app: app, package: package).update else { return nil }
        self = update
    }

    static func review(app: InstalledApp, package: PublisherPackage) -> (update: Self?, block: String?) {
        guard let installed = AppVersion(app.version), let offered = AppVersion(package.version), installed < offered,
              AppRelease.supportsSystem(package.minimumSystem) else { return (nil, nil) }
        let update = Self(app, package)
        if let reason = update.blocked() { return (nil, reason) }
        return (update, nil)
    }

    // Only the system Applications directory may be writable by the macOS admin group.
    static func allowedParent(_ parent: URL, home: URL, owner: uid_t, group: gid_t, mode: mode_t) -> Bool {
        guard getuid() != 0, getuid() == geteuid(), mode & 0o002 == 0 else { return false }
        if parent.path == "/Applications" {
            return owner == 0 && (mode & 0o020 == 0 || group == 80)
        }
        return parent.path == home.appending(path: "Applications").path && owner == getuid() && mode & 0o020 == 0
    }

    private func blocked() -> String? {
        let apps = Applications()
        let parent = app.url.deletingLastPathComponent()
        guard app.url.lastPathComponent == package.signer.name + ".app" else {
            return "This copy has a different name from the signed publisher package."
        }
        guard let root = directoryInfo(parent),
              Self.allowedParent(parent, home: apps.home, owner: root.st_uid, group: root.st_gid, mode: root.st_mode),
              access(parent.path, W_OK | X_OK) == 0, app.blocked == nil else {
            return "This installation needs a writable, trusted Applications folder. TidyBeacon won’t request administrator access."
        }
        guard let file = directoryInfo(app.url), file.st_uid == getuid(), file.st_mode & 0o022 == 0 else {
            return "Direct replacement requires an app owned by you and protected against changes by other users."
        }
        if parent.path == "/Applications" {
            let brew = BrewUpdates()
            if brew.available {
                guard let managed = try? brew.receiptPaths(), !managed.contains(app.url) else {
                    return "Check Homebrew first. TidyBeacon couldn’t rule out a package-managed installation."
                }
            }
        }
        guard (try? apps.shared(app)) == false else {
            return "Another copy may share this app’s identifier. Review copies in App Manager."
        }
        guard apps.stillInstalled(app), trusted(app), apps.stillInstalled(app) else {
            return "The current copy, publisher signature or update feed couldn’t be verified. Check the app’s own updater."
        }
        return nil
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
        return Self.validSignature(app.url, rule: Self.requirement(id: signer.bundleID, team: signer.team))
    }

    static func requirement(id: String, team: String) -> String {
        """
        anchor apple generic and identifier "\(id)" and certificate leaf[subject.OU] = "\(team)"
        and certificate 1[field.1.2.840.113635.100.6.2.6] exists
        and certificate leaf[field.1.2.840.113635.100.6.1.13] exists
        """
    }

    static func validSignature(_ url: URL, rule: String) -> Bool {
        var code: SecStaticCode?
        var requirement: SecRequirement?
        let flags = SecCSFlags(rawValue: kSecCSCheckAllArchitectures | kSecCSCheckNestedCode
            | kSecCSStrictValidate | kSecCSRestrictSymlinks)
        guard SecStaticCodeCreateWithPath(url as CFURL, [], &code) == errSecSuccess, let code,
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
        guard blocked() == nil else { throw PublisherError.changed }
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
        try Self.extract(data, into: stage)
        let target = stage.appending(path: appURL.lastPathComponent, directoryHint: .isDirectory)
        guard let candidate = Applications().inspect(target), trusted(candidate, replacement: true)
        else { throw PublisherError.untrusted }
        try Self.run("/usr/sbin/spctl", ["--assess", "--type", "execute", target.path])
        try Task.checkCancellation()
        guard let current = directoryInfo(stage), TrashRecovery.sameObject(Stamp(created), current),
              current.st_mode & 0o077 == 0, blocked() == nil else { throw PublisherError.changed }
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

    static func extract(_ data: Data, into stage: URL) throws {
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
