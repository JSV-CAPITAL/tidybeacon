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

    var bundle: URL { URL(filePath: path, directoryHint: .isDirectory) }

    private static func inventory(_ home: URL) -> Applications {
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
              Leftovers(apps: apps).permitted(bundleID) else { return false }
        return true
    }

    static func capture(_ app: InstalledApp, in apps: Applications) throws -> Self? {
        guard !app.sharedData, let tree = app.bundle?.recoveryTree,
              let parent = directoryInfo(app.url.deletingLastPathComponent()),
              parent.st_uid == getuid() || (parent.st_uid == 0 && app.url.deletingLastPathComponent().path == "/Applications")
        else { return nil }
        let signature = try AppIntegrity().check(app, in: apps).status
        let owner = Self(path: app.url.path, bundleID: app.bundleID, directory: app.directoryStamp,
                         tree: tree, signature: signature)
        return owner.permitted(in: inventory(apps.home)) ? owner : nil
    }

    func destination(_ original: String, home: URL) -> URL? {
        let apps = Self.inventory(home)
        guard permitted(in: apps) else { return nil }
        if original == path { return bundle }
        // Deep caches inside Application Support have additional layout requirements.
        return apps.related(bundleID).first {
            $0.0.path == original && $0.0.pathComponents.count == home.pathComponents.count + 3
        }?.0
    }

    func matches(_ location: URL, home: URL) throws -> Bool {
        let apps = Self.inventory(home)
        guard permitted(in: apps), let info = directoryInfo(location), info.st_uid == getuid(),
              TrashRecovery.sameObject(directory, info),
              let current = apps.inspect(location), current.blocked == nil, current.bundleID == bundleID,
              try ToolItem.capture(location, label: "")?.recoveryTree == tree,
              try AppIntegrity().check(current, in: apps).status == signature,
              try !apps.sharesData(current),
              let after = directoryInfo(location), Stamp(after) == Stamp(info)
        else { return false }
        return true
    }
}

extension TrashRecovery {
    public var application: URL? { ticket.app?.bundle }
    public var isAppBundle: Bool { application?.path == original.path }

    static func recordAppItem(_ item: ToolItem, app: InstalledApp, home: URL,
                              move: (URL) throws -> URL?) throws -> Self? {
        guard let parent = directoryInfo(item.url.deletingLastPathComponent()),
              let before = metadata(item.url), Stamp(before) == item.rootStamp,
              before.st_mode & S_IFMT == (item.url.hasDirectoryPath ? S_IFDIR : S_IFREG)
        else { throw CocoaError(.fileReadUnknown) }
        guard app.recoveryPaths.contains(item.url), app.removed == nil else {
            _ = try move(item.url)
            return nil
        }
        guard let owner = app.recoveryOwner, owner.destination(item.url.path, home: home) != nil,
              parent.st_uid == getuid() || (parent.st_uid == 0 && item.url == app.url &&
                item.url.deletingLastPathComponent().path == "/Applications"),
              before.st_uid == getuid(), item.recoveryTree != nil,
              item.url.hasDirectoryPath || FileItem.eligible(before)
        else { throw CocoaError(.fileReadNoPermission) }
        let bin = home.appending(path: ".Trash", directoryHint: .isDirectory)
        guard let target = try move(item.url), target.isFileURL,
              target.deletingLastPathComponent().path == bin.path,
              let trash = directoryInfo(bin), trash.st_uid == getuid(),
              let after = metadata(target), sameObject(Stamp(before), after), after.st_size == before.st_size,
              let current = directoryInfo(item.url.deletingLastPathComponent()), sameObject(Stamp(parent), current)
        else { return nil }
        let ticket = Ticket(id: UUID(), name: target.lastPathComponent, parent: Stamp(parent),
                            file: Stamp(after), size: after.st_size,
                            tree: item.url.hasDirectoryPath ? item.recoveryTree : nil, app: owner)
        return reopen(ticket, path: item.url.path, home: home)
    }
}
