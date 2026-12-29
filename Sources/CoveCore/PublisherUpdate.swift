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

// Pinned to stable releases. A signing key or distribution change requires a reviewed change here.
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
    // steipete/CodexBar v0.88.3 packaging scripts and jordanbaird/Ice 0.11.12 plist + project settings.
    static let codexBar = Signer(bundleID: "com.steipete.codexbar", name: "CodexBar",
                                 feed: "raw.githubusercontent.com/steipete/CodexBar/main/appcast.xml",
                                 key: "AGCY8w5vHirVfGGDGc8Szc5iuOqupZSh9pMj/Qs67XI=", team: "Y5PE65HELJ")
    // steipete/{RepoBar v0.13.2, Trimmy v0.12.1} Scripts/package_app.sh and sign-and-notarize.sh.
    static let repoBar = Signer(bundleID: "com.steipete.repobar", name: "RepoBar",
                                feed: "raw.githubusercontent.com/steipete/RepoBar/main/appcast.xml",
                                key: "AGCY8w5vHirVfGGDGc8Szc5iuOqupZSh9pMj/Qs67XI=", team: "Y5PE65HELJ")
    static let trimmy = Signer(bundleID: "com.steipete.trimmy", name: "Trimmy",
                               feed: "raw.githubusercontent.com/steipete/Trimmy/main/appcast.xml",
                               key: "AGCY8w5vHirVfGGDGc8Szc5iuOqupZSh9pMj/Qs67XI=", team: "Y5PE65HELJ")
    static let ice = Signer(bundleID: "com.jordanbaird.Ice", name: "Ice",
                            feed: "jordanbaird.github.io/ice-releases/appcast.xml",
                            key: "3nfIGMOD8DALPE8vIdFo2tUOIVc2MVbzhc+2J9JLn+Q=", team: "K2ATHQPJDP")
    // rxhanson/Rectangle 24496c1 (Info.plist and Release project settings),
    // iina/iina v1.5.2 (Info.plist and Configs/{iina,Deployment}.xcconfig).
    static let rectangle = Signer(bundleID: "com.knollsoft.Rectangle", name: "Rectangle",
                                  feed: "rectangleapp.com/downloads/updates.xml",
                                  key: "lpt9M3PhocbZ3MZiLH+crEqRfU11kfoNzGxSqiEIdvM=", team: "XSYZ3E4B7D")
    static let iina = Signer(bundleID: "com.colliderli.iina", name: "IINA", feed: "www.iina.io/appcast.xml",
                             key: "UpwCRYfYOg0OGgQHY6RUdrV29yPcdkvxGlEfq46r6a0=", team: "67CQ77V27R")
    // MonitorControl/MonitorControl v4.4.0 Info.plist and Release project settings.
    static let monitorControl = Signer(bundleID: "app.monitorcontrol.MonitorControl", name: "MonitorControl",
                                       feed: "monitorcontrol.app/appcast2.xml",
                                       key: "ITSTMp8AypsLawojJ+UR3tm2mN18AFoNMvXf1G3t62s=", team: "299YSU96J7")
    static let diskImageSigners = [rectangle, iina, monitorControl]
    static let supported = [iTerm, appCleaner, sloth, latest, itsycal, keyboardCleanTool, codexBar, ice, repoBar, trimmy]
        + diskImageSigners

    let signer: Signer
    let build: String
    let minimumSystem: String
    let version: String
    let url: URL
    let bytes: Int64
    let signature: Data
    var isDiskImage: Bool { url.pathExtension == "dmg" }

    init?(enclosure: XMLElement, id: String, version: String, build: String, minimumSystem: String) {
        func attribute(_ name: String) -> String? {
            enclosure.attributes?.first { $0.name == name }?.stringValue
        }
        guard version.wholeMatch(of: /[0-9]+\.[0-9]+(\.[0-9]+)?/) != nil, AppVersion(version) != nil,
              AppVersion(minimumSystem) != nil, let enclosureURL = attribute("url"),
              id == Self.iTerm.bundleID || build.wholeMatch(of: /[1-9][0-9]{0,8}/) != nil else { return nil }
        let address: String
        var portal: String?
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
            portal = "https://github.com/freemacsoft/appcleaner/releases/download/\(tag)/\(file)"
            guard version.wholeMatch(of: /[0-9]+\.[0-9]+\.[0-9]+/) != nil,
                  attribute("sparkle:version") == build, attribute("sparkle:shortVersionString") == version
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
        case Self.codexBar.bundleID:
            signer = Self.codexBar
            guard version.wholeMatch(of: /[0-9]+\.[0-9]+\.[0-9]+/) != nil else { return nil }
            address = "https://github.com/steipete/CodexBar/releases/download/v\(version)/CodexBar-macos-universal-\(version).zip"
        case Self.repoBar.bundleID, Self.trimmy.bundleID:
            signer = id == Self.repoBar.bundleID ? Self.repoBar : Self.trimmy
            guard version.wholeMatch(of: /[0-9]+\.[0-9]+\.[0-9]+/) != nil,
                  attribute("type") == "application/octet-stream" else { return nil }
            address = "https://github.com/steipete/\(signer.name)/releases/download/v\(version)/\(signer.name)-\(version).zip"
        case Self.ice.bundleID:
            signer = Self.ice
            guard version.wholeMatch(of: /[0-9]+\.[0-9]+\.[0-9]+/) != nil else { return nil }
            address = "https://github.com/jordanbaird/ice-releases/releases/download/\(version)/Ice.zip"
        case Self.rectangle.bundleID, Self.iina.bundleID, Self.monitorControl.bundleID:
            guard version.wholeMatch(of: /[0-9]+\.[0-9]+\.[0-9]+/) != nil,
                  attribute("type") == "application/octet-stream" else { return nil }
            if id == Self.rectangle.bundleID {
                signer = Self.rectangle
                address = "https://download.rectangleapp.com/Rectangle\(version).dmg"
            } else if id == Self.monitorControl.bundleID {
                signer = Self.monitorControl
                address = "https://github.com/MonitorControl/MonitorControl/releases/download/v\(version)/MonitorControl.\(version).dmg"
            } else {
                signer = Self.iina
                // Pin both the publisher's portal and the direct mirror. Never follow a portal redirect.
                let file = "IINA.v\(version).dmg"
                portal = "https://dl-portal.iina.io/" + file
                address = "https://dl.iina.io/" + file
            }
        default: return nil
        }
        guard enclosureURL == (portal ?? address),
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
              plist["CFBundleVersion"] as? String == build
        else { return false }
        if isDiskImage || signer == Self.repoBar || signer == Self.trimmy {
            guard versionString == version, let minimum = plist["LSMinimumSystemVersion"] as? String,
                  AppVersion(minimum) == AppVersion(minimumSystem) else { return false }
        }
        return Self.compatible(plist)
    }

    static func compatible(_ plist: [String: Any]) -> Bool {
        guard let minimum = plist["LSMinimumSystemVersion"] as? String, AppRelease.supportsSystem(minimum)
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

    // GitHub releases use a short-lived asset URL. Allow one handoff only for the pinned repository.
    var assetRepository: String? {
        if signer == Self.codexBar { return "1097695258" }
        if signer == Self.ice { return "744101650" }
        if signer == Self.monitorControl { return "103784142" }
        if signer == Self.repoBar { return "1102879031" }
        if signer == Self.trimmy { return "1097298513" }
        return nil
    }

    func assetURL(_ location: String) -> URL? {
        guard let assetRepository, location.utf8.count <= 8192,
              let url = URL(string: location, encodingInvalidCharacters: false),
              let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              parts.scheme == "https", parts.host == "release-assets.githubusercontent.com",
              parts.user == nil, parts.password == nil, parts.port == nil, parts.fragment == nil,
              parts.percentEncodedQuery?.isEmpty == false,
              let uuid = UUID(uuidString: url.lastPathComponent),
              parts.percentEncodedPath == "/github-production-release-asset/\(assetRepository)/" + uuid.uuidString.lowercased()
        else { return nil }
        return url
    }

    func download() async throws -> Data {
        let catalog = AppCatalog()
        guard let feed = URL(string: "https://" + signer.feed) else { throw PublisherError.changed }
        let metadata = try await catalog.fetchRelease(feed)
        guard let release = AppRelease.publisherRelease(metadata, id: signer.bundleID), !release.requiresNewerSystem,
              release.package == self else { throw PublisherError.changed }
        let session = AppCatalog.session(timeout: 90)
        defer { session.invalidateAndCancel() }
        var endpoint = url
        if assetRepository != nil {
            let (_, redirect) = try await session.bytes(from: url)
            guard let http = redirect as? HTTPURLResponse, http.url == url, http.statusCode == 302,
                  let location = http.value(forHTTPHeaderField: "Location"), let asset = assetURL(location)
            else { throw PublisherError.untrusted }
            endpoint = asset
        }
        let (stream, response) = try await session.bytes(from: endpoint)
        guard response.url == endpoint, (response as? HTTPURLResponse)?.statusCode == 200,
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

enum PublisherError: LocalizedError {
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
    public var isDiskImage: Bool { package.isDiskImage }
    #if arch(arm64)
    public static let requiredArchitecture = "Apple silicon (arm64)"
    #else
    public static let requiredArchitecture = "Intel (x86_64)"
    #endif
    public var downloadHost: String {
        package.assetRepository == nil ? package.url.host ?? "" : "GitHub via release-assets.githubusercontent.com"
    }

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

    private func blocked(preparing: Bool = false) -> String? {
        let apps = Applications()
        guard preparing || PublisherRecovery.available(for: package.signer, home: apps.home) else {
            return "An earlier update needs review or its recovery record is unavailable. Check App Updates first."
        }
        if let reason = Self.installationBlock(app, signer: package.signer, apps: apps) { return reason }
        guard apps.stillInstalled(app), Self.trusted(app, signer: package.signer),
              apps.stillInstalled(app) else {
            return "The current copy, compatibility, publisher signature or update feed couldn’t be verified. Check the app’s own updater."
        }
        if package.isDiskImage || package.assetRepository != nil {
            guard let plist = try? apps.readPlist(app.url), plist.stamp == app.plistStamp,
                  let build = plist.dict["CFBundleVersion"] as? String,
                  build.wholeMatch(of: /[1-9][0-9]{0,8}/) != nil,
                  let current = Int(build), let next = Int(package.build), next > current else {
                return "The publisher’s build number isn’t a verified upgrade. Check in the app."
            }
        }
        return nil
    }

    static func installationBlock(_ app: InstalledApp, signer: PublisherPackage.Signer, apps: Applications) -> String? {
        let parent = app.url.deletingLastPathComponent()
        guard app.url.lastPathComponent == signer.name + ".app" else {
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
        return nil
    }

    static func trusted(_ app: InstalledApp, signer: PublisherPackage.Signer, replacement: PublisherPackage? = nil) -> Bool {
        guard app.bundleID == signer.bundleID, app.name == signer.name, app.blocked == nil,
              let info = directoryInfo(app.url), info.st_uid == getuid(), info.st_mode & 0o022 == 0,
              metadata(app.url.appending(path: "Contents/_MASReceipt")) == nil, errno == ENOENT,
              let plist = try? Applications().readPlist(app.url), plist.stamp == app.plistStamp,
              plist.dict["SUPublicEDKey"] as? String == signer.key,
              plist.dict["SUFeedURL"] as? String == "https://" + signer.feed else { return false }
        // The original must also be compatible in case it needs to be restored.
        guard replacement?.matchesReplacement(plist.dict) ?? PublisherPackage.compatible(plist.dict),
              let binary = plist.dict["CFBundleExecutable"] as? String else { return false }
        let executable = app.url.appending(path: "Contents/MacOS").appending(component: binary)
        #if arch(arm64)
        let cpu = CPU_TYPE_ARM64
        #else
        let cpu = CPU_TYPE_X86_64
        #endif
        guard let cpus = CFBundleCopyExecutableArchitecturesForURL(executable as CFURL) as? [NSNumber],
              cpus.contains(NSNumber(value: cpu)) else { return false }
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
        let slot = UUID()
        let stage = parent.appending(path: ".TidyBeacon-\(slot.uuidString)", directoryHint: .isDirectory)
        guard mkdir(stage.path, 0o700) == 0, let created = directoryInfo(stage) else { throw PublisherError.changed }
        var recovery: PublisherRecovery
        do {
            recovery = try PublisherRecovery.prepare(app, version: latest, signer: package.signer,
                                                     slot: slot, apps: Applications())
        } catch {
            if let current = directoryInfo(stage), TrashRecovery.sameObject(Stamp(created), current) {
                _ = rmdir(stage.path)
            }
            throw error
        }
        if package.isDiskImage {
            try PublisherDiskImage.extract(data, into: stage, appName: package.signer.name, authentic: package.authentic) {
                try recovery.record($0)
            }
        } else {
            try Self.extract(data, into: stage)
        }
        let target = stage.appending(path: appURL.lastPathComponent, directoryHint: .isDirectory)
        guard let candidate = Applications().inspect(target), Self.trusted(candidate, signer: package.signer, replacement: package)
        else { throw PublisherError.untrusted }
        recovery = try recovery.beginExchange(app, candidate)
        try Self.run("/usr/sbin/spctl", ["--assess", "--type", "execute", target.path])
        try Task.checkCancellation()
        guard let current = directoryInfo(stage), TrashRecovery.sameObject(Stamp(created), current),
              current.st_mode & 0o077 == 0, blocked(preparing: true) == nil, recovery.readyForExchange
        else { throw PublisherError.changed }
        do {
            guard !isRunning(bundleID) else { throw BrewError.running }
            try Self.swap(app, candidate) { installed in
                Self.trusted(installed, signer: package.signer, replacement: package)
            }
            try recovery.finishInstall(isRunning: isRunning, retire: retire)
        } catch PublisherError.rolledBack {
            throw PublisherError.rolledBack
        } catch {
            throw PublisherError.inspect(stage.path)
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
                    output: FileHandle = .nullDevice, timeout: Duration = .seconds(120),
                    interruptible: Bool = true) throws {
        if interruptible { try Task.checkCancellation() }
        let task = Process()
        task.executableURL = URL(fileURLWithPath: path)
        task.arguments = arguments
        task.environment = ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin"]
        task.standardInput = input
        task.standardOutput = output
        task.standardError = FileHandle.nullDevice
        try task.run()
        let deadline = ContinuousClock.now + timeout
        while task.isRunning {
            if (interruptible && Task.isCancelled) || ContinuousClock.now >= deadline {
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
