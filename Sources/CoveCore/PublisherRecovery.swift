import Darwin
import Foundation

/// A journal of identities, never a list of arbitrary paths or instructions to resume an update.
public struct PublisherRecovery: Identifiable, Sendable {
    private struct Copy: Codable, Sendable {
        let directory, plist: Stamp
        let version: String

        init(_ app: InstalledApp) {
            directory = app.directoryStamp
            plist = app.plistStamp
            version = app.version
        }

        func matches(_ app: InstalledApp) -> Bool {
            guard version == app.version, plist == app.plistStamp, let info = directoryInfo(app.url),
                  Stamp(info) == app.directoryStamp else { return false }
            return TrashRecovery.sameObject(directory, info)
        }
    }

    private struct Receipt: Codable, Sendable {
        let slot: UUID
        let system: Bool
        let parent, stage: Stamp
        let original, replacement: Copy
    }

    private struct State {
        let live: InstalledApp
        let staged: InstalledApp?
        let updated: Bool
    }

    private let signer: PublisherPackage.Signer
    private let apps: Applications
    private let receipt: Receipt?
    private let stamp: Stamp
    public let installedVersion: String?
    public let stagedVersion: String?
    public let canRestore: Bool
    public var name: String { signer.name }
    public var id: String { signer.bundleID }
    public var stageURL: URL? {
        guard let receipt else { return nil }
        return parent(receipt).appending(path: ".TidyBeacon-\(receipt.slot.uuidString)", directoryHint: .isDirectory)
    }
    public var appURL: URL? {
        receipt.map { parent($0).appending(path: name + ".app", directoryHint: .isDirectory) }
    }
    private func parent(_ receipt: Receipt) -> URL {
        receipt.system ? apps.roots[0] : apps.home.appending(path: "Applications", directoryHint: .isDirectory)
    }
    private static func file(_ signer: PublisherPackage.Signer, home: URL) -> SupportFile {
        SupportFile(home: home, filename: "Publisher-\(signer.bundleID).json")
    }
    private var file: SupportFile { Self.file(signer, home: apps.home) }

    static func available(for signer: PublisherPackage.Signer, home: URL) -> Bool {
        guard let record = try? file(signer, home: home).read() else { return false }
        return record.stamp == nil
    }

    public static func pending() -> [Self] {
        PublisherPackage.supported.compactMap { pending(for: $0, apps: Applications()) }
    }

    static func pending(for signer: PublisherPackage.Signer, apps: Applications) -> Self? {
        guard let record = try? file(signer, home: apps.home).read(), let stamp = record.stamp else { return nil }
        let receipt = record.data.flatMap { try? JSONDecoder().decode(Receipt.self, from: $0) }
        let item = Self(signer: signer, apps: apps, receipt: receipt, stamp: stamp,
                        installedVersion: nil, stagedVersion: nil, canRestore: false)
        guard let state = item.state() else { return item }
        return Self(signer: signer, apps: apps, receipt: receipt, stamp: stamp,
                    installedVersion: state.live.version, stagedVersion: state.staged?.version,
                    canRestore: state.updated && state.staged != nil)
    }

    // Written synchronously before RENAME_SWAP. An existing journal must never be overwritten.
    static func begin(_ old: InstalledApp, _ new: InstalledApp, signer: PublisherPackage.Signer,
                      slot: UUID, apps: Applications) throws -> Self {
        let parent = old.url.deletingLastPathComponent()
        let stage = parent.appending(path: ".TidyBeacon-\(slot.uuidString)", directoryHint: .isDirectory)
        guard let root = directoryInfo(parent), let dir = directoryInfo(stage),
              let before = AppVersion(old.version), let after = AppVersion(new.version), before < after,
              old.bundleID == signer.bundleID, new.bundleID == old.bundleID,
              old.url.lastPathComponent == signer.name + ".app", new.url.lastPathComponent == old.url.lastPathComponent,
              new.url.deletingLastPathComponent().path == stage.path,
              PublisherUpdate.allowedParent(parent, home: apps.home, owner: root.st_uid, group: root.st_gid, mode: root.st_mode),
              dir.st_uid == getuid(), dir.st_mode & 0o077 == 0,
              try FileManager.default.contentsOfDirectory(atPath: stage.path) == [old.url.lastPathComponent],
              apps.stillInstalled(old), apps.inspect(new.url)?.directoryStamp == new.directoryStamp,
              apps.inspect(new.url)?.plistStamp == new.plistStamp else { throw PublisherError.changed }
        let receipt = Receipt(slot: slot, system: parent.path == "/Applications", parent: Stamp(root),
                              stage: Stamp(dir), original: Copy(old), replacement: Copy(new))
        let stamp = try file(signer, home: apps.home).write(JSONEncoder().encode(receipt), replacing: nil)
        return Self(signer: signer, apps: apps, receipt: receipt, stamp: stamp,
                    installedVersion: old.version, stagedVersion: new.version, canRestore: false)
    }

    // Reconstruct the side of the exchange from both identities, including crashes before a status write.
    private func state() -> State? {
        guard let receipt, let appURL, let stageURL, (try? file.read())?.stamp == stamp,
              let before = AppVersion(receipt.original.version), let after = AppVersion(receipt.replacement.version),
              before < after, let root = directoryInfo(parent(receipt)), TrashRecovery.sameObject(receipt.parent, root),
              PublisherUpdate.allowedParent(parent(receipt), home: apps.home, owner: root.st_uid,
                                            group: root.st_gid, mode: root.st_mode),
              let stage = directoryInfo(stageURL), TrashRecovery.sameObject(receipt.stage, stage),
              stage.st_uid == getuid(), stage.st_mode & 0o077 == 0,
              let live = apps.inspect(appURL), live.bundleID == id,
              let entries = try? FileManager.default.contentsOfDirectory(atPath: stageURL.path) else { return nil }
        let updated = receipt.replacement.matches(live)
        guard updated || receipt.original.matches(live) else { return nil }
        if entries.isEmpty { return State(live: live, staged: nil, updated: updated) }
        guard entries == [appURL.lastPathComponent],
              let staged = apps.inspect(stageURL.appending(path: appURL.lastPathComponent, directoryHint: .isDirectory)),
              staged.bundleID == id, (updated ? receipt.original : receipt.replacement).matches(staged) else { return nil }
        return State(live: live, staged: staged, updated: updated)
    }

    private func verified(_ app: InstalledApp) -> Bool {
        PublisherUpdate.trusted(app, signer: signer)
    }

    func finishInstall(isRunning: (String) -> Bool, retire: (URL) throws -> Void) throws {
        guard let current = state(), current.updated, current.staged != nil else { throw PublisherError.changed }
        try finish(current, isRunning: isRunning, retire: retire, verify: verified)
    }

    /// Never downloads, launches or silently retries. The UI confirms the fate of both copies first.
    public func resolve(restorePrevious: Bool, isRunning: (String) -> Bool) throws {
        try resolve(restorePrevious: restorePrevious, isRunning: isRunning, retire: {
            try FileManager.default.trashItem(at: $0, resultingItemURL: nil)
        }, verify: verified, assess: {
            try PublisherUpdate.run("/usr/sbin/spctl", ["--assess", "--type", "execute", $0.path])
        })
    }

    func resolve(restorePrevious: Bool, isRunning: (String) -> Bool, retire: (URL) throws -> Void,
                 verify: (InstalledApp) -> Bool, assess: (URL) throws -> Void) throws {
        guard !isRunning(id) else { throw BrewError.running }
        guard let current = state(), current.live.version == installedVersion, current.staged?.version == stagedVersion,
              PublisherUpdate.installationBlock(current.live, signer: signer, apps: apps) == nil
        else { throw PublisherError.changed }
        guard restorePrevious else {
            try assess(current.live.url)
            try finish(current, isRunning: isRunning, retire: retire, verify: verify)
            return
        }
        guard canRestore, current.updated, let prior = current.staged, verify(current.live), verify(prior)
        else { throw PublisherError.untrusted }
        try assess(prior.url)
        guard let checked = state(), checked.updated, checked.staged != nil,
              !isRunning(id) else { throw PublisherError.changed }
        try PublisherUpdate.swap(current.live, prior, verify: verify)
        guard let restored = state(), !restored.updated, restored.staged != nil else { throw PublisherError.changed }
        try finish(restored, isRunning: isRunning, retire: retire, verify: verify)
    }

    private func finish(_ current: State, isRunning: (String) -> Bool,
                        retire: (URL) throws -> Void, verify: (InstalledApp) -> Bool) throws {
        guard verify(current.live), current.staged.map(verify) != false,
              let checked = state(), checked.live.directoryStamp == current.live.directoryStamp,
              checked.staged?.directoryStamp == current.staged?.directoryStamp else { throw PublisherError.changed }
        guard !isRunning(id) else { throw BrewError.running }
        if let staged = checked.staged { try retire(staged.url) }
        guard let final = state(), final.staged == nil, final.live.directoryStamp == current.live.directoryStamp,
              let stageURL, let receipt else { throw PublisherError.changed }
        try file.forget(stamp)
        if let stage = directoryInfo(stageURL), TrashRecovery.sameObject(receipt.stage, stage) {
            _ = rmdir(stageURL.path) // Never recursively remove an uncertain staging folder.
        }
    }
}
