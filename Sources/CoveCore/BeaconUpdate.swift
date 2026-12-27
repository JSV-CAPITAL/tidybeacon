import Darwin
import Foundation
import Security

/// The running signed app supplies the trust policy. A feed cannot choose its own key or publisher.
public struct BeaconUpdate: Sendable {
    public struct Offer: Sendable {
        public let release: BeaconRelease
        fileprivate let envelope: Data
    }

    enum Failure: LocalizedError {
        case location, identity, changed, recovery

        var errorDescription: String? {
            switch self {
            case .location: "Updates require your own writable TidyBeacon.app in Applications and a private recovery folder on the same volume."
            case .identity: "TidyBeacon couldn’t verify the application, its signer, update source or supported processors."
            case .changed: "The installation or update changed. Reopen TidyBeacon and check again."
            case .recovery: "The saved copy can’t be matched to this installation. Review the recovery folder in Finder."
            }
        }
    }

    private struct Receipt: Codable {
        struct Copy: Codable {
            let directory: Stamp
            let plist: Stamp
            let version: String
            let build: Int

            init(_ app: InstalledApp, build: Int) {
                directory = app.directoryStamp
                plist = app.plistStamp
                version = app.version
                self.build = build
            }

            func matches(_ app: InstalledApp, build: Int) -> Bool {
                guard let info = directoryInfo(app.url) else { return false }
                return TrashRecovery.sameObject(directory, info) && plist == app.plistStamp &&
                    version == app.version && self.build == build
            }
        }

        let slot: UUID
        let old: Copy
        let new: Copy
    }

    private let home: URL
    private let current: InstalledApp
    private let build: Int
    private let feed: URL
    private let publicKey: Data
    private let team: String?
    private let verifier: BeaconRelease.Verifier
    private var record: SupportFile { SupportFile(home: home, filename: "TidyBeacon-Update.json") }
    public var backups: URL { home.appending(path: "Library/Application Support/DiskCove/Updates", directoryHint: .isDirectory) }

    public static func installed() throws -> Self? {
        let bundle = Bundle.main
        guard let info = bundle.infoDictionary else { throw Failure.identity }
        guard info["TBUpdateFeed"] != nil || info["TBUpdateKey"] != nil || info["TBUpdateTeam"] != nil else { return nil }
        guard let source = info["TBUpdateFeed"] as? String, let feed = URL(string: source),
              let encoded = info["TBUpdateKey"] as? String, let key = Data(base64Encoded: encoded),
              let team = info["TBUpdateTeam"] as? String, team.wholeMatch(of: /[A-Z0-9]{10}/) != nil
        else { throw BeaconRelease.Failure.configuration }
        var code: SecCode?
        var requirement: SecRequirement?
        let rule = PublisherUpdate.requirement(id: "org.diskcove.app", team: team)
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code,
              SecRequirementCreateWithString(rule as CFString, [], &requirement) == errSecSuccess, let requirement,
              SecCodeCheckValidity(code, [], requirement) == errSecSuccess else { throw Failure.identity }
        let engine = try Self(home: FileManager.default.homeDirectoryForCurrentUser, url: bundle.bundleURL,
                              feed: feed, publicKey: key, team: team)
        guard info["CFBundleVersion"] as? String == String(engine.build),
              info["CFBundleShortVersionString"] as? String == engine.current.version else { throw Failure.changed }
        return engine
    }

    #if DEBUG
    init(fixtureHome: URL, feed: URL, publicKey: Data) throws {
        guard fixtureHome.path != FileManager.default.homeDirectoryForCurrentUser.path else { throw Failure.location }
        try self.init(home: fixtureHome, url: fixtureHome.appending(path: "Applications/TidyBeacon.app", directoryHint: .isDirectory),
                      feed: feed, publicKey: publicKey, team: nil)
    }
    #endif

    private init(home: URL, url: URL, feed: URL, publicKey: Data, team: String?) throws {
        self.home = home
        self.feed = feed
        self.publicKey = publicKey
        self.team = team
        verifier = try .init(publicKey: publicKey, origin: feed)
        guard let app = Applications().inspect(url), let number = Self.number(app) else { throw Failure.identity }
        current = app
        build = number
        try validateCurrent()
    }

    private static func number(_ app: InstalledApp) -> Int? {
        guard let metadata = try? Applications().readPlist(app.url), metadata.stamp == app.plistStamp,
              let raw = metadata.dict["CFBundleVersion"] as? String, let value = Int(raw),
              String(value) == raw, value > 0 else { return nil }
        return value
    }

    private func validateCurrent() throws {
        let parent = current.url.deletingLastPathComponent()
        guard let root = directoryInfo(parent),
              PublisherUpdate.allowedParent(parent, home: home, owner: root.st_uid, group: root.st_gid, mode: root.st_mode),
              access(parent.path, W_OK | X_OK) == 0 else { throw Failure.location }
        guard let live = Applications().inspect(current.url), live.directoryStamp == current.directoryStamp,
              live.plistStamp == current.plistStamp else { throw Failure.changed }
        guard trusted(live) else { throw Failure.identity }
    }

    private func trusted(_ app: InstalledApp) -> Bool {
        let file = app.url.appending(path: "Contents/MacOS/TidyBeacon")
        guard app.bundleID == "org.diskcove.app", app.url.lastPathComponent == "TidyBeacon.app", app.blocked == nil,
              let root = directoryInfo(app.url), root.st_uid == getuid(), root.st_mode & 0o022 == 0,
              let plist = try? Applications().readPlist(app.url), plist.stamp == app.plistStamp,
              plist.dict["CFBundleExecutable"] as? String == "TidyBeacon",
              plist.dict["CFBundleShortVersionString"] as? String == app.version,
              plist.dict["TBUpdateFeed"] as? String == feed.absoluteString,
              plist.dict["TBUpdateKey"] as? String == publicKey.base64EncodedString(),
              plist.dict["TBUpdateTeam"] as? String == team,
              let minimum = plist.dict["LSMinimumSystemVersion"] as? String, AppRelease.supportsSystem(minimum),
              metadata(app.url.appending(path: "Contents/_MASReceipt")) == nil, errno == ENOENT,
              let arches = CFBundleCopyExecutableArchitecturesForURL(file as CFURL) as? [NSNumber],
              arches.contains(NSNumber(value: CPU_TYPE_ARM64)), arches.contains(NSNumber(value: CPU_TYPE_X86_64))
        else { return false }
        if let team {
            return PublisherUpdate.validSignature(app.url, rule: PublisherUpdate.requirement(id: app.bundleID, team: team))
        }
        #if DEBUG
        return PublisherUpdate.validSignature(app.url, rule: "identifier \"org.diskcove.app\"")
        #else
        return false
        #endif
    }

    private func assess(_ app: InstalledApp) throws {
        guard trusted(app) else { throw Failure.identity }
        if team != nil { try PublisherUpdate.run("/usr/sbin/spctl", ["--assess", "--type", "execute", app.url.path]) }
    }

    private func release(_ envelope: Data) throws -> BeaconRelease? {
        try verifier.verify(envelope, installedVersion: current.version, installedBuild: build)
    }

    public func check() async throws -> Offer? {
        try validateCurrent()
        let data = try await AppCatalog.download(feed, limit: BeaconRelease.maxManifestBytes, timeout: 15)
        return try release(data).map { Offer(release: $0, envelope: data) }
    }

    public func install(_ offer: Offer) async throws {
        try validateCurrent()
        guard let release = try release(offer.envelope) else { throw Failure.changed }
        let data = try await AppCatalog.download(release.archive, limit: release.bytes, timeout: 90)
        try install(manifest: offer.envelope, archive: data)
    }

    private func privateDirectory(_ url: URL, create: Bool = false) throws -> stat {
        if create, mkdir(url.path, 0o700) != 0, errno != EEXIST { throw Failure.location }
        guard let root = directoryInfo(url), root.st_uid == getuid(), root.st_mode & 0o022 == 0,
              root.st_dev == current.directoryStamp.device, root.st_flags & UInt32(SF_DATALESS) == 0
        else { throw Failure.location }
        return root
    }

    func install(manifest: Data, archive: Data, confirm: (URL) -> Bool = { _ in true }) throws {
        try Task.checkCancellation()
        try validateCurrent()
        guard let target = try release(manifest) else { throw Failure.changed }
        try target.verifyArchive(archive)
        _ = try privateDirectory(home.appending(path: "Library/Application Support"))
        _ = try privateDirectory(backups.deletingLastPathComponent(), create: true)
        _ = try privateDirectory(backups, create: true)
        let previous = try record.read()
        let slot = UUID()
        let stage = backups.appending(path: slot.uuidString, directoryHint: .isDirectory)
        guard mkdir(stage.path, 0o700) == 0 else { throw Failure.location }
        let created = try privateDirectory(stage)
        var preserve = false
        defer {
            if !preserve, let dir = directoryInfo(stage), TrashRecovery.sameObject(Stamp(created), dir) {
                try? FileManager.default.removeItem(at: stage)
            }
        }
        try PublisherUpdate.extract(archive, into: stage)
        let url = stage.appending(path: "TidyBeacon.app", directoryHint: .isDirectory)
        guard try FileManager.default.contentsOfDirectory(atPath: stage.path) == ["TidyBeacon.app"],
              let candidate = Applications().inspect(url), candidate.version == target.version,
              Self.number(candidate) == target.build,
              try Applications().readPlist(url)?.dict["LSMinimumSystemVersion"] as? String == target.minimumSystem
        else { throw Failure.identity }
        try assess(candidate)
        try validateCurrent()
        try Task.checkCancellation()
        guard TrashRecovery.sameObject(Stamp(created), try privateDirectory(stage)),
              let fresh = Applications().inspect(url), fresh.directoryStamp == candidate.directoryStamp,
              fresh.plistStamp == candidate.plistStamp, trusted(fresh), target.expires > Date() else { throw Failure.changed }
        let receipt = Receipt(slot: slot, old: .init(current, build: build), new: .init(candidate, build: target.build))
        // Record both identities before the atomic exchange. Never dispose of a slot that could contain the original.
        let stamp = try record.write(JSONEncoder().encode(receipt), replacing: previous.stamp)
        preserve = true
        do {
            try PublisherUpdate.swap(current, candidate) { installed in
                receipt.new.matches(installed, build: target.build) && trusted(installed) && confirm(installed.url)
            }
        } catch {
            if let live = Applications().inspect(current.url), receipt.old.matches(live, build: build),
               let remaining = Applications().inspect(url), receipt.new.matches(remaining, build: target.build) {
                if let data = previous.data { _ = try? record.write(data, replacing: stamp) }
                else { try? record.forget(stamp) }
            }
            throw error
        }
    }

    private func savedCopy() throws -> (app: InstalledApp, receipt: Receipt)? {
        try validateCurrent()
        let saved = try record.read()
        guard saved.stamp != nil else { return nil }
        guard let data = saved.data, let receipt = try? JSONDecoder().decode(Receipt.self, from: data) else {
            throw Failure.recovery
        }
        // An interrupted preparation or completed rollback already has the original in place.
        if receipt.old.matches(current, build: build) { return nil }
        let directory = backups.appending(path: receipt.slot.uuidString, directoryHint: .isDirectory)
        _ = try privateDirectory(backups)
        _ = try privateDirectory(directory)
        guard receipt.new.matches(current, build: build), receipt.old.build < build,
              let app = Applications().inspect(directory.appending(path: "TidyBeacon.app", directoryHint: .isDirectory)),
              let number = Self.number(app), receipt.old.matches(app, build: number), trusted(app)
        else { throw Failure.recovery }
        return (app, receipt)
    }

    public func rollbackVersion() throws -> String? { try savedCopy()?.app.version }

    public func rollback() throws {
        guard let saved = try savedCopy() else { throw Failure.recovery }
        try assess(saved.app)
        try validateCurrent()
        try Task.checkCancellation()
        try PublisherUpdate.swap(current, saved.app) { restored in
            saved.receipt.old.matches(restored, build: saved.receipt.old.build) && trusted(restored)
        }
    }
}
