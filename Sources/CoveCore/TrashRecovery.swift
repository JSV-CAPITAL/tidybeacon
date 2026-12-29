import AppKit
import Darwin
import Foundation

/// A receipt for a regular file or a verified cache or build folder in this account's home Trash.
public struct TrashRecovery: Identifiable, Sendable {
    struct Ticket: Codable, Sendable {
        let id: UUID
        let name: String
        let parent: Stamp
        let file: Stamp
        let size: Int64
        var tree: Data?
        var app: AppRecovery?
        var support: Stamp?
    }

    public var id: UUID { ticket.id }
    public var isFolder: Bool { ticket.tree != nil }
    public let original: URL
    public let trashed: URL
    let ticket: Ticket

    // A saved record can only name a direct child of this account's Trash.
    static func reopen(_ ticket: Ticket, path: String, home: URL) -> Self? {
        func safe(_ name: String) -> Bool {
            !name.isEmpty && !name.hasPrefix(".") && !name.contains("/") && !name.contains("\0")
        }
        guard safe(ticket.name), ticket.size > 0 else { return nil }
        if let owner = ticket.app {
            guard let original = owner.destination(path, home: home),
                  AppRecovery.inventory(home).inCacheRoot(original) == (ticket.support != nil),
                  ticket.name.rangeOfCharacter(from: .controlCharacters) == nil,
                  original.hasDirectoryPath ? ticket.tree?.count == 32 : ticket.tree == nil,
                  path != owner.path || ticket.tree == owner.tree else { return nil }
            let bin = home.appending(path: ".Trash", directoryHint: .isDirectory)
            return Self(original: original, trashed: bin.appending(component: ticket.name,
                        directoryHint: original.hasDirectoryPath ? .isDirectory : .notDirectory), ticket: ticket)
        }
        guard path.hasPrefix(home.path + "/") else { return nil }
        let parts = path.dropFirst(home.path.count + 1).split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard parts.count >= 2, parts.allSatisfy(safe) else { return nil }
        let bin = home.appending(path: ".Trash", directoryHint: .isDirectory)
        if let tree = ticket.tree {
            let original = URL(filePath: path, directoryHint: .isDirectory)
            let desktop = AdvancedStorage(home: home).desktopCache(at: original) != nil
            guard tree.count == 32, original.path == path, path.rangeOfCharacter(from: .controlCharacters) == nil,
                  ticket.support == nil || desktop,
                  BrowserStorage(home: home).browser(for: original) != nil || XcodeStorage(home: home).isOutputPath(original)
                    || desktop
            else { return nil }
            return Self(original: original, trashed: bin.appending(component: ticket.name, directoryHint: .isDirectory), ticket: ticket)
        }
        guard ticket.support == nil,
              !parts.dropLast().contains(where: { ["applications", "node_modules", "deriveddata", "vendor"].contains($0.lowercased()) })
        else { return nil }
        if parts[0].lowercased() == "library" {
            let mail = ["Library", "Containers", "com.apple.mail", "Data", "Library", "Mail Downloads"]
            let attachment = parts.starts(with: mail) && parts.count == mail.count + 2
                && UUID(uuidString: parts[mail.count]) != nil
            guard attachment || (parts.count >= 3 && ["Caches", "Logs"].contains(parts[1])) else { return nil }
        }
        let target = bin.appending(component: ticket.name, directoryHint: .notDirectory)
        return Self(original: URL(filePath: path, directoryHint: .notDirectory), trashed: target, ticket: ticket)
    }

    static func trash(_ url: URL) throws -> Self? {
        let bin = FileManager.default.homeDirectoryForCurrentUser.appending(path: ".Trash", directoryHint: .isDirectory)
        return try record(url, bin: bin, move: moveToTrash)
    }

    static func moveToTrash(_ source: URL) throws -> URL? {
        var destination: NSURL?
        try FileManager.default.trashItem(at: source, resultingItemURL: &destination)
        return destination as URL?
    }

    static func recordFolder(_ item: ToolItem, home: URL, move: (URL) throws -> URL?) throws -> Self? {
        let parent = item.url.deletingLastPathComponent()
        let bin = home.appending(path: ".Trash", directoryHint: .isDirectory)
        guard let directory = directoryInfo(parent), directory.st_uid == getuid(),
              let before = directoryInfo(item.url), before.st_uid == getuid() else { throw RecoveryError.changed }
        var support: Stamp?
        if let cache = AdvancedStorage(home: home).desktopCache(at: item.url) {
            guard let folder = AppRecovery.inventory(home).cacheSupport(item.url, contentsAt: item.url, id: cache.bundle),
                  Stamp(before) == item.rootStamp, item.isCurrent() else { throw RecoveryError.cache }
            support = Stamp(folder)
        }
        if let journal = CleanupJournal.current, let tree = item.recoveryTree {
            try journal.prepare(item.url, before: before, parent: directory, tree: tree, support: support)
            guard item.isCurrent() else { throw RecoveryError.changed }
        }
        // A successful move can still lack a receipt, e.g. linked frameworks or an inaccessible Trash.
        guard let target = try move(item.url), let tree = item.recoveryTree, target.isFileURL,
              target.deletingLastPathComponent().pathComponents == bin.pathComponents,
              let trash = directoryInfo(bin), trash.st_uid == getuid(),
              let after = directoryInfo(target), sameObject(Stamp(before), after),
              let current = directoryInfo(parent), sameObject(Stamp(directory), current) else { return nil }
        let ticket = Ticket(id: UUID(), name: target.lastPathComponent, parent: Stamp(directory),
                            file: Stamp(after), size: after.st_size, tree: tree, support: support)
        return reopen(ticket, path: item.url.path, home: home)
    }

    static func record(_ source: URL, bin: URL, move: (URL) throws -> URL?) throws -> Self? {
        let folder = source.deletingLastPathComponent()
        guard let directory = directoryInfo(folder), let before = metadata(source), FileItem.eligible(before) else {
            throw CocoaError(.fileReadNoPermission)
        }
        try CleanupJournal.current?.prepare(source, before: before, parent: directory)
        // Finder can rename a file in Trash. Never guess the name or report a failed move
        // just because the resulting file is inaccessible.
        guard let target = try move(source), target.isFileURL,
              target.deletingLastPathComponent().pathComponents == bin.pathComponents,
              let trash = directoryInfo(bin), trash.st_uid == getuid(), directory.st_uid == getuid(),
              let after = metadata(target), sameObject(Stamp(before), after),
              before.st_size == after.st_size, FileItem.eligible(after) else { return nil }
        let ticket = Ticket(id: UUID(), name: target.lastPathComponent, parent: Stamp(directory),
                            file: Stamp(after), size: after.st_size)
        return Self(original: source, trashed: target, ticket: ticket)
    }

    static func sameObject(_ stamp: Stamp, _ current: stat) -> Bool {
        let now = Stamp(current)
        return stamp.device == now.device && stamp.inode == now.inode
            && stamp.birth == now.birth && stamp.birthNanos == now.birthNanos
    }

    var canRestore: Bool { (try? checkAndRestore(move: false)) != nil }
    public func isAvailable() async -> Bool { canRestore }

    public func unavailableReason(ignoring ignored: IgnoreList) -> String? {
        unavailableReason(ignoring: ignored, accompanying: nil)
    }

    func unavailableReason(ignoring ignored: IgnoreList, accompanying: AppRecovery?) -> String? {
        guard !isIgnored(by: ignored) else { return RecoveryError.ignored.localizedDescription }
        do { try checkAndRestore(move: false, accompanying: accompanying); return nil }
        catch { return error.localizedDescription }
    }

    public func restore() throws { try checkAndRestore(move: true) }

    public func isIgnored(by ignored: IgnoreList) -> Bool {
        ignored.overlaps(original) || ignored.overlaps(trashed) || application.map(ignored.overlaps) == true
    }

    public static func restore(_ files: [Self], ignoring ignored: IgnoreList) -> [ActivityRecord] {
        restoreOrder(files).map { file in
            let failure: String?
            do {
                try Task.checkCancellation()
                guard !file.isIgnored(by: ignored) else { throw RecoveryError.ignored }
                try file.restore()
                failure = nil
            } catch RecoveryError.unverified {
                let message = RecoveryError.unverified.localizedDescription
                return ActivityRecord(.restore, title: file.original.lastPathComponent,
                                      detail: file.original.path + "\n" + message, failure: message)
            } catch let reason as FileUseFailure {
                var record = ActivityRecord(.restore, title: file.original.lastPathComponent,
                                            failure: reason.localizedDescription, receipt: file)
                record.fileUseFailure = reason
                return record
            } catch { failure = error.localizedDescription }
            return ActivityRecord(.restore, title: file.original.lastPathComponent, failure: failure, receipt: file)
        }
    }

    public static func restoreOrder(_ files: [Self]) -> [Self] {
        files.filter(\.isAppBundle) + files.filter { !$0.isAppBundle }
    }

    private func eligible(_ info: stat) -> Bool {
        if !isFolder { return FileItem.eligible(info) }
        return info.st_mode & S_IFMT == S_IFDIR && info.st_uid == getuid()
            && info.st_flags & UInt32(SF_DATALESS | UF_IMMUTABLE | SF_IMMUTABLE) == 0
    }

    func checkAndRestore(move: Bool, accompanying: AppRecovery? = nil,
                         isRunning: (String) -> Bool = { !NSRunningApplication.runningApplications(withBundleIdentifier: $0).isEmpty },
                         xcodeBusy: () -> Bool = XcodeStorage.isBusy) throws {
        func openFolder(_ url: URL) throws -> Int32 {
            let fd = url.deletingLastPathComponent().withUnsafeFileSystemRepresentation {
                $0.map { Darwin.open($0, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW_ANY) } ?? -1
            }
            guard fd >= 0 else { throw RecoveryError.changed }
            return fd
        }
        let from = try openFolder(trashed)
        defer { close(from) }
        let to = try openFolder(original)
        defer { close(to) }
        var dir = stat()
        var item = stat()
        let name = trashed.lastPathComponent
        guard fstat(from, &dir) == 0, dir.st_uid == getuid(),
              fstat(to, &dir) == 0, Self.sameObject(ticket.parent, dir),
              dir.st_uid == getuid() || (isAppBundle && dir.st_uid == 0 && original.deletingLastPathComponent().path == "/Applications"),
              fstatat(from, name, &item, AT_SYMLINK_NOFOLLOW) == 0, eligible(item),
              Stamp(item) == ticket.file, item.st_size == ticket.size else {
            throw RecoveryError.changed
        }
        guard fstatat(to, original.lastPathComponent, &item, AT_SYMLINK_NOFOLLOW) != 0, errno == ENOENT
        else { throw RecoveryError.occupied }
        let home = trashed.deletingLastPathComponent().deletingLastPathComponent()
        if let owner = ticket.app {
            guard !CleanupRules.running(owner.bundleID, check: isRunning) else { throw RecoveryError.busy(owner.bundle.lastPathComponent) }
            if move { try FileUseChecks.requireIdle(trashed, regularFile: !isFolder) }
            if !isAppBundle, let tree = ticket.tree {
                guard try ToolItem.capture(trashed, label: "")?.recoveryTree == tree else { throw RecoveryError.changed }
            }
            if let support = ticket.support {
                guard let folder = AppRecovery.inventory(home).cacheSupport(original, contentsAt: trashed, id: owner.bundleID),
                      Self.sameObject(support, folder) else { throw RecoveryError.cache }
            }
            if !move && !isAppBundle && accompanying == owner {
                // Only a verified bundle in this same cleanup can satisfy a preview dependency.
                guard metadata(owner.bundle) == nil, errno == ENOENT else { throw RecoveryError.occupied }
            } else {
                guard try owner.matches(isAppBundle ? trashed : owner.bundle, home: home) else { throw RecoveryError.app }
            }
            guard !CleanupRules.running(owner.bundleID, check: isRunning) else { throw RecoveryError.busy(owner.bundle.lastPathComponent) }
            if move, !isAppBundle {
                guard let installed = directoryInfo(owner.bundle), Self.sameObject(owner.directory, installed)
                else { throw RecoveryError.app }
            }
        } else if let tree = ticket.tree {
            let browsers = BrowserStorage(home: home)
            let advanced = AdvancedStorage(home: home)
            if move { try FileUseChecks.requireIdle(trashed) }
            guard try ToolItem.capture(trashed, label: "")?.recoveryTree == tree else { throw RecoveryError.changed }
            if let browser = browsers.browser(for: original) {
                guard browsers.safe(original.deletingLastPathComponent()) else { throw RecoveryError.changed }
                guard !browser.bundleIDs.contains(where: isRunning) else { throw RecoveryError.busy(browser.name) }
            } else if let cache = advanced.desktopCache(at: original) {
                guard AppRecovery.inventory(home).cacheSupport(original, contentsAt: trashed, id: cache.bundle) != nil
                else { throw RecoveryError.cache }
                guard !cache.running(isRunning) else { throw RecoveryError.busy("the app and its helpers") }
            } else {
                guard XcodeStorage(home: home).validParent(of: original) else { throw RecoveryError.changed }
                guard !xcodeBusy() else { throw RecoveryError.build }
            }
        }
        if let support = ticket.support {
            guard let folder = directoryInfo(AppRecovery.inventory(home).supportRoot(of: original)),
                  Self.sameObject(support, folder) else { throw RecoveryError.cache }
        }
        guard move else { return }
        let held = openat(from, name, O_RDONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW)
        guard held >= 0 else { throw RecoveryError.changed }
        defer { close(held) }
        guard let parent = directoryInfo(original.deletingLastPathComponent()), Self.sameObject(ticket.parent, parent),
              fstat(held, &item) == 0, eligible(item),
              Stamp(item) == ticket.file, item.st_size == ticket.size else { throw RecoveryError.changed }
        try FileUseChecks.checkCancellation()
        // Both directories are pinned and the kernel refuses to overwrite any destination.
        guard renameatx_np(from, name, to, original.lastPathComponent, UInt32(RENAME_EXCL)) == 0 else {
            throw errno == EEXIST ? RecoveryError.occupied : RecoveryError.changed
        }
        // Rename changes ctime. Compare the destination to the pinned file's new stamp.
        // If the outcome is ambiguous, never rename another item back over the source.
        guard restoredFileMatches(held, destination: to, before: item) else { throw RecoveryError.unverified }
        if isAppBundle, let owner = ticket.app {
            guard (try? owner.matches(original, home: home)) == true else { throw RecoveryError.unverified }
        } else if let tree = ticket.tree, (try? ToolItem.capture(original, label: "")?.recoveryTree) != tree {
            throw RecoveryError.unverified
        }
    }

    func restoredFileMatches(_ held: Int32, destination: Int32, before: stat) -> Bool {
        var after = stat(), installed = stat()
        guard let parent = directoryInfo(original.deletingLastPathComponent()), Self.sameObject(ticket.parent, parent),
              fstat(held, &after) == 0, Self.sameObject(ticket.file, after), eligible(after),
              after.st_size == ticket.size, after.st_mode == before.st_mode,
              after.st_mtimespec.tv_sec == before.st_mtimespec.tv_sec,
              after.st_mtimespec.tv_nsec == before.st_mtimespec.tv_nsec,
              fstatat(destination, original.lastPathComponent, &installed, AT_SYMLINK_NOFOLLOW) == 0,
              eligible(installed), installed.st_size == ticket.size, Stamp(installed) == Stamp(after)
        else { return false }
        return true
    }

    private enum RecoveryError: LocalizedError {
        case occupied, changed, ignored, unverified, busy(String), build, app, cache

        var errorDescription: String? {
            switch self {
            case .cache: "The original support folder or container changed, or the cache layout is no longer recognized."
            case .app: "Couldn’t verify the original app, signature or ownership. Restore the app first or review in Finder."
            case .unverified: "Put Back couldn’t be verified. Check the original location and Trash in Finder before retrying."
            case .ignored: "The item or its location is on the Ignore List."
            case .busy(let app): "Quit \(app) before putting this item back."
            case .build: "Quit Xcode and finish active builds before putting this item back."
            case .occupied: "Another item already uses that name. Nothing was replaced. Review both copies in Finder."
            case .changed: "The item, its contents or its original folder changed or is unavailable. Check Trash in Finder."
            }
        }
    }
}
