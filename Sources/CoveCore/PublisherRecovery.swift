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
        let original: Copy
        let replacement: Copy?
        var preparing: String?
        var image: PublisherDiskImage.Checkpoint?
    }

    public enum PreparationAction: Equatable, Sendable {
        case clear, trashImage, eject(URL)
    }

    private struct State {
        let live: InstalledApp
        let staged: InstalledApp?
        let updated: Bool
        var preparation: PreparationAction?
    }

    private let signer: PublisherPackage.Signer
    private let apps: Applications
    private var receipt: Receipt?
    private var stamp: Stamp
    public let installedVersion: String?
    public let stagedVersion: String?
    public let canRestore: Bool
    public private(set) var preparation: PreparationAction?
    public var intendedVersion: String? { receipt?.preparing }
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
                    canRestore: state.updated && state.staged != nil, preparation: state.preparation)
    }

    // Claim the private, empty slot before passing any bytes to ditto or hdiutil.
    static func prepare(_ old: InstalledApp, version: String, signer: PublisherPackage.Signer,
                        slot: UUID, apps: Applications) throws -> Self {
        let parent = old.url.deletingLastPathComponent()
        let stage = parent.appending(path: ".TidyBeacon-\(slot.uuidString)", directoryHint: .isDirectory)
        guard let root = directoryInfo(parent), let dir = directoryInfo(stage),
              let before = AppVersion(old.version), let after = AppVersion(version), before < after,
              old.bundleID == signer.bundleID, old.url.lastPathComponent == signer.name + ".app",
              PublisherUpdate.allowedParent(parent, home: apps.home, owner: root.st_uid, group: root.st_gid, mode: root.st_mode),
              dir.st_uid == getuid(), dir.st_mode & 0o077 == 0, dir.st_dev == root.st_dev,
              try FileManager.default.contentsOfDirectory(atPath: stage.path).isEmpty, apps.stillInstalled(old)
        else { throw PublisherError.changed }
        let receipt = Receipt(slot: slot, system: parent.path == "/Applications", parent: Stamp(root),
                              stage: Stamp(dir), original: Copy(old), replacement: nil, preparing: version)
        let stamp = try file(signer, home: apps.home).write(JSONEncoder().encode(receipt), replacing: nil)
        return Self(signer: signer, apps: apps, receipt: receipt, stamp: stamp,
                    installedVersion: old.version, stagedVersion: nil, canRestore: false)
    }

    mutating func record(_ image: PublisherDiskImage.Checkpoint) throws {
        guard var receipt, receipt.preparing != nil, receipt.replacement == nil,
              let current = contents(), receipt.original.matches(current.live),
              receipt.image?.mounted != true, image.mounted == (receipt.image != nil)
        else { throw PublisherError.changed }
        if let previous = receipt.image {
            var initial = image
            initial.volume = nil
            guard initial == previous else { throw PublisherError.changed }
        }
        receipt.image = image
        stamp = try file.write(JSONEncoder().encode(receipt), replacing: stamp)
        self.receipt = receipt
    }

    // Promote only the same journal and slot. Keep v0.36 exchange receipts readable.
    func beginExchange(_ old: InstalledApp, _ new: InstalledApp) throws -> Self {
        guard let receipt, let preparing = receipt.preparing, receipt.replacement == nil,
              let current = contents(), receipt.original.matches(current.live), apps.stillInstalled(old),
              old.url == appURL, old.directoryStamp == current.live.directoryStamp,
              let version = AppVersion(new.version), version == AppVersion(preparing),
              new.bundleID == id, new.url.lastPathComponent == old.url.lastPathComponent,
              new.url.deletingLastPathComponent().path == stageURL?.path,
              current.entries == [old.url.lastPathComponent],
              apps.inspect(new.url)?.directoryStamp == new.directoryStamp,
              apps.inspect(new.url)?.plistStamp == new.plistStamp else { throw PublisherError.changed }
        let record = Receipt(slot: receipt.slot, system: receipt.system, parent: receipt.parent,
                             stage: receipt.stage, original: receipt.original, replacement: Copy(new))
        let saved = try file.write(JSONEncoder().encode(record), replacing: stamp)
        return Self(signer: signer, apps: apps, receipt: record, stamp: saved,
                    installedVersion: old.version, stagedVersion: new.version, canRestore: false)
    }

    // Reconstruct the side of the exchange from both identities, including crashes before a status write.
    private func contents() -> (live: InstalledApp, entries: Set<String>)? {
        guard let receipt, let appURL, let stageURL, (try? file.read())?.stamp == stamp,
              let root = directoryInfo(parent(receipt)), TrashRecovery.sameObject(receipt.parent, root),
              PublisherUpdate.allowedParent(parent(receipt), home: apps.home, owner: root.st_uid,
                                            group: root.st_gid, mode: root.st_mode),
              let stage = directoryInfo(stageURL), TrashRecovery.sameObject(receipt.stage, stage),
              stage.st_dev == root.st_dev, stage.st_uid == getuid(), stage.st_mode & 0o077 == 0,
              let live = apps.inspect(appURL), live.bundleID == id,
              let entries = try? FileManager.default.contentsOfDirectory(atPath: stageURL.path) else { return nil }
        return (live, Set(entries))
    }

    private func state() -> State? {
        guard let receipt, let appURL, let stageURL, let (live, entries) = contents(),
              let before = AppVersion(receipt.original.version) else { return nil }
        if let preparing = receipt.preparing {
            guard receipt.replacement == nil, let after = AppVersion(preparing), before < after,
                  receipt.original.matches(live), receipt.original.directory == live.directoryStamp
            else { return nil }
            var action = PreparationAction.clear
            if let image = receipt.image {
                do {
                    if let mount = try PublisherDiskImage.inspect(image, in: stageURL) {
                        guard entries == ["release.dmg", "volumes"] else { return nil }
                        action = .eject(mount)
                    } else {
                        guard entries.isSubset(of: ["release.dmg", "volumes"]) else { return nil }
                        if entries.contains("release.dmg") { action = .trashImage }
                    }
                } catch { return nil }
            } else if !entries.isEmpty { return nil }
            return State(live: live, staged: nil, updated: false, preparation: action)
        }
        guard receipt.image == nil, let replacement = receipt.replacement,
              let after = AppVersion(replacement.version), before < after else { return nil }
        let updated = replacement.matches(live)
        guard updated || receipt.original.matches(live) else { return nil }
        if entries.isEmpty { return State(live: live, staged: nil, updated: updated) }
        guard entries == [appURL.lastPathComponent],
              let staged = apps.inspect(stageURL.appending(path: appURL.lastPathComponent, directoryHint: .isDirectory)),
              staged.bundleID == id, (updated ? receipt.original : replacement).matches(staged) else { return nil }
        return State(live: live, staged: staged, updated: updated)
    }

    var readyForExchange: Bool {
        guard let current = state() else { return false }
        return !current.updated && current.staged != nil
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
        if let action = current.preparation {
            guard !restorePrevious, action == preparation, let stageURL, let receipt, verify(current.live)
            else { throw PublisherError.changed }
            try assess(current.live.url)
            if action == .trashImage { try FileUseChecks.requireIdle(stageURL) }
            try Task.checkCancellation()
            guard state()?.preparation == action, !isRunning(id) else { throw PublisherError.changed }
            switch action {
            case .eject:
                guard let image = receipt.image else { throw PublisherError.changed }
                try PublisherDiskImage.eject(image, in: stageURL)
                return // Disposing of detached files requires a separate review.
            case .trashImage:
                try retire(stageURL.appending(path: "release.dmg"))
            case .clear:
                break
            }
            guard state()?.preparation == .clear, let snapshot = contents() else { throw PublisherError.changed }
            if snapshot.entries == ["volumes"] {
                guard rmdir(stageURL.appending(path: "volumes").path) == 0 else { throw PublisherError.changed }
            }
            try clearEmptyStage()
            return
        }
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
              current.preparation == nil else { throw PublisherError.changed }
        try clearEmptyStage()
    }

    private func clearEmptyStage() throws {
        guard let stageURL, let receipt, contents()?.entries.isEmpty == true else { throw PublisherError.changed }
        try file.forget(stamp)
        if let stage = directoryInfo(stageURL), TrashRecovery.sameObject(receipt.stage, stage) {
            _ = rmdir(stageURL.path) // Never recursively remove an uncertain staging folder.
        }
    }
}
