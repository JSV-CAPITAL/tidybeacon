import Darwin
import Foundation

/// Binds a Trash ticket to the exact signed installation reviewed before removal.
/// The saved path is untrusted. Only direct Applications children and exact related
/// paths derived from the verified identifier can be destinations.
struct AppRecovery: Codable, Equatable, Sendable {
    let path: String
    let bundleID: String
    let directory: Stamp
    let tree: Data
    let signature: IntegrityRow.Status
    let sandboxed: Bool?

    var bundle: URL { URL(filePath: path, directoryHint: .isDirectory) }

    static func inventory(_ home: URL) -> Applications {
        // An isolated home must never resolve receipts into the host's /Applications.
        let system = home.path == FileManager.default.homeDirectoryForCurrentUser.path
            ? URL(filePath: "/Applications", directoryHint: .isDirectory)
            : home.appending(path: "Applications", directoryHint: .isDirectory)
        return Applications(home: home, applications: system)
    }

    private func permitted(in apps: Applications) -> Bool {
        guard path.rangeOfCharacter(from: .controlCharacters) == nil, path == bundle.path,
              !bundle.lastPathComponent.hasPrefix("."), bundle.pathExtension.lowercased() == "app",
              apps.roots.contains(where: { $0.appending(component: bundle.lastPathComponent).path == path }),
              signature == .verified || signature == .adHoc, tree.count == 32,
              Leftovers(apps: apps).permitted(bundleID) || CleanupRules.desktopApp(bundleID) != nil else { return false }
        return true
    }

    // Accept just the canonical two-hop framework layout. Read link text from a pinned
    // parent and inspect the concrete version directly, never by resolving a link.
    static func frameworkTarget(_ link: URL, in bundle: URL, stamp: Stamp) -> String? {
        let base = bundle.appending(path: "Contents/Frameworks", directoryHint: .isDirectory)
        let parts = link.pathComponents
        guard parts.starts(with: base.pathComponents) else { return nil }
        let relative = Array(parts.dropFirst(base.pathComponents.count))
        guard (2...3).contains(relative.count), relative[0].hasSuffix(".framework") else { return nil }
        let framework = base.appending(component: relative[0], directoryHint: .isDirectory)
        let name = framework.deletingPathExtension().lastPathComponent
        let versions = framework.appending(path: "Versions", directoryHint: .isDirectory)
        let current = versions.appending(path: "Current", directoryHint: .notDirectory)
        func text(_ url: URL) -> String? {
            let fd = Darwin.open(url.deletingLastPathComponent().path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW_ANY)
            guard fd >= 0 else { return nil }
            defer { close(fd) }
            var bytes = [UInt8](repeating: 0, count: Int(PATH_MAX))
            let count = bytes.withUnsafeMutableBytes { buffer in
                readlinkat(fd, url.lastPathComponent, buffer.baseAddress!.assumingMemoryBound(to: CChar.self), buffer.count)
            }
            guard count > 0, count < bytes.count else { return nil }
            return String(bytes: bytes.prefix(count), encoding: .utf8)
        }
        guard !name.isEmpty, !name.hasPrefix("."), name.rangeOfCharacter(from: .controlCharacters) == nil,
              let version = text(current), version.wholeMatch(of: /[a-zA-Z0-9][a-zA-Z0-9._-]*/) != nil else { return nil }
        let concrete = versions.appending(component: version, directoryHint: .isDirectory)
        guard let folder = directoryInfo(concrete), folder.st_uid == getuid(), folder.st_dev == stamp.device,
              let binary = metadata(concrete.appending(component: name, directoryHint: .notDirectory)),
              binary.st_mode & S_IFMT == S_IFREG, binary.st_uid == getuid(), binary.st_nlink == 1,
              binary.st_dev == stamp.device, let target = text(link), metadata(link).map(Stamp.init) == stamp else { return nil }
        if relative.count == 3 {
            return relative[1] == "Versions" && relative[2] == "Current" && target == version ? target : nil
        }
        let leaf = relative[1]
        guard target == "Versions/Current/" + leaf else { return nil }
        if leaf != name {
            guard ["Resources", "Headers", "PrivateHeaders", "Modules"].contains(leaf),
                  let dir = directoryInfo(concrete.appending(component: leaf, directoryHint: .isDirectory)),
                  dir.st_uid == getuid(), dir.st_dev == stamp.device else { return nil }
        }
        return target
    }

    static func assess(_ app: InstalledApp, in apps: Applications) throws -> (owner: Self?, reason: String?) {
        guard !app.sharedData else { return (nil, "Another copy may share these files or ownership is uncertain.") }
        guard let parent = directoryInfo(app.url.deletingLastPathComponent()),
              parent.st_uid == getuid() || (parent.st_uid == 0 && app.url.deletingLastPathComponent().path == "/Applications")
        else { return (nil, "The Applications folder owner couldn’t be verified.") }
        let installed: InstalledApp
        if let removal = app.removed {
            guard removal.isCurrent(in: apps), let current = apps.inspect(removal.url) else {
                return (nil, "The original app could not be verified in Trash.")
            }
            installed = current
        } else { installed = app }
        guard let tree = try installed.bundle?.recoveryTree ?? ToolItem.appSnapshot(installed.url)?.tree else {
            return (nil, "The bundle has unsupported links, shared files or files owned by another user.")
        }
        let result = try AppIntegrity().check(installed, in: apps)
        let signature = result.status
        guard signature == .verified || signature == .adHoc else { return (nil, result.detail) }
        let owner = Self(path: app.url.path, bundleID: app.bundleID, directory: app.directoryStamp,
                         tree: tree, signature: signature, sandboxed: result.sandboxed ? true : nil)
        guard owner.permitted(in: inventory(apps.home)) else { return (nil, "The installation path or identifier is unsupported.") }
        return (owner, nil)
    }

    func destination(_ original: String, home: URL) -> URL? {
        let apps = Self.inventory(home)
        guard permitted(in: apps) else { return nil }
        if original == path { return bundle }
        if !Leftovers(apps: apps).permitted(bundleID) {
            return CleanupRules.desktopApp(bundleID)?.caches(in: home).first { $0.url.path == original }?.url
        }
        return apps.related(bundleID, sandboxed: sandboxed == true).first { $0.0.path == original }?.0
    }

    func matches(_ location: URL, home: URL) throws -> Bool {
        let apps = Self.inventory(home)
        guard permitted(in: apps), let info = directoryInfo(location), info.st_uid == getuid(),
              TrashRecovery.sameObject(directory, info),
              let current = apps.inspect(location), current.blocked == nil, current.bundleID == bundleID,
              try ToolItem.appSnapshot(location)?.tree == tree else { return false }
        let integrity = try AppIntegrity().check(current, in: apps)
        guard integrity.status == signature, sandboxed != true || integrity.sandboxed,
              try !apps.sharesData(current),
              let after = directoryInfo(location), Stamp(after) == Stamp(info)
        else { return false }
        return true
    }
}

extension TrashRecovery {
    public var application: URL? { ticket.app?.bundle }
    public var isAppBundle: Bool { application?.path == original.path }

    static func recordAppItem(_ item: ToolItem, app: InstalledApp, home: URL, movedApp: URL? = nil,
                              validateApp: () -> Bool, move: (URL) throws -> URL?) throws -> Self? {
        guard let parent = directoryInfo(item.url.deletingLastPathComponent()),
              let before = metadata(item.url), Stamp(before) == item.rootStamp,
              before.st_mode & S_IFMT == (item.url.hasDirectoryPath ? S_IFDIR : S_IFREG)
        else { throw CocoaError(.fileReadUnknown) }
        var owner: AppRecovery?
        if app.recoveryPaths.contains(item.url) {
            guard let reviewed = app.recoveryOwner, reviewed.destination(item.url.path, home: home) != nil,
                  parent.st_uid == getuid() || (parent.st_uid == 0 && item.url == app.url &&
                    item.url.deletingLastPathComponent().path == "/Applications"),
                  before.st_uid == getuid(), item.url == app.url || item.recoveryTree != nil,
                  item.url.hasDirectoryPath || FileItem.eligible(before)
            else { throw CocoaError(.fileReadNoPermission) }
            owner = reviewed
        }
        var support: Stamp?
        let apps = AppRecovery.inventory(home)
        if apps.requiresOwner(item.url, id: app.bundleID) || (owner != nil && (app.removed != nil || movedApp != nil)) {
            // Check the signed bundle even when it already moved to Trash.
            let location = movedApp ?? app.removed?.url ?? app.url
            guard let owner, try owner.matches(location, home: home), item.isCurrent() else {
                throw CocoaError(.fileReadUnknown)
            }
        }
        if apps.inCacheRoot(item.url) {
            guard let reviewed = app.cacheParents[item.url], sameObject(reviewed.parent, parent),
                  let folder = apps.cacheSupport(item.url, contentsAt: item.url, id: app.bundleID),
                  sameObject(reviewed.support, folder)
            else { throw CocoaError(.fileReadUnknown) }
            support = Stamp(folder)
        }
        let tree = item.url == app.url ? owner?.tree : (item.url.hasDirectoryPath ? item.recoveryTree : nil)
        if let journal = CleanupJournal.current, owner != nil || journal.resumable {
            // Even a Finder-only move must leave a durable intent before a resumable batch can advance.
            try journal.prepare(item.url, before: before, parent: parent, tree: tree, app: owner, support: support,
                                finderOnly: owner == nil)
            guard item.isCurrent() else { throw CocoaError(.fileReadUnknown) }
        }
        // A cache walk can take long enough for a relaunch, reinstall or path swap.
        // Recheck both recoverable and Finder-only moves before handing the path to Trash.
        guard validateApp(),
              support == nil || directoryInfo(apps.supportRoot(of: item.url)).map(Stamp.init) == support,
              directoryInfo(item.url.deletingLastPathComponent()).map(Stamp.init) == Stamp(parent),
              metadata(item.url).map(Stamp.init) == item.rootStamp else { throw CocoaError(.fileReadUnknown) }
        try Task.checkCancellation()
        let target = try move(item.url)
        guard let owner, let target, target.isFileURL else { return nil }
        let bin = home.appending(path: ".Trash", directoryHint: .isDirectory)
        guard target.deletingLastPathComponent().path == bin.path,
              let trash = directoryInfo(bin), trash.st_uid == getuid(),
              let after = metadata(target), sameObject(Stamp(before), after), after.st_size == before.st_size,
              let current = directoryInfo(item.url.deletingLastPathComponent()), sameObject(Stamp(parent), current)
        else { return nil }
        let ticket = Ticket(id: UUID(), name: target.lastPathComponent, parent: Stamp(parent),
                            file: Stamp(after), size: after.st_size,
                            tree: tree,
                            app: owner, support: support)
        return reopen(ticket, path: item.url.path, home: home)
    }
}
