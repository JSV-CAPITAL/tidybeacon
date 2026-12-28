import Darwin
import Foundation

public struct Leftovers: Sendable {
    private let apps: Applications

    public init() { apps = Applications() }

    init(apps: Applications) { self.apps = apps }

    init(home: URL, applications: URL) {
        apps = Applications(home: home, applications: applications)
    }

    private enum InventoryError: LocalizedError {
        case incomplete
        var errorDescription: String? {
            "Some installed apps couldn’t be checked. Leftover cleanup is unavailable until the application folders can be read."
        }
    }

    // Related apps can use the same data even when their full bundle IDs differ.
    private func namespace(_ id: String) -> String {
        id.lowercased().split(separator: ".").prefix(2).joined(separator: ".")
    }

    func permitted(_ id: String) -> Bool {
        let name = id.lowercased()
        let protected = ["apple", "icloud", "webkit", "diskcove", "system", "group", "shared", "common"]
        return name.wholeMatch(of: /[a-z]+(\.[a-z0-9][a-z0-9-]*){2,}/) != nil
            && !name.split(separator: ".").contains { protected.contains(String($0)) }
    }

    private func children(_ directory: URL) throws -> [URL] {
        guard let info = directoryInfo(directory), info.st_flags & UInt32(SF_DATALESS) == 0 else {
            throw CocoaError(.fileReadNoPermission)
        }
        return try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [])
    }

    private func identifier(_ bundle: URL) throws -> String {
        let dictionary = try apps.readPlist(bundle)?.dict ?? apps.wrappedBundle(bundle)?.dict
        guard let id = dictionary?["CFBundleIdentifier"] as? String, !id.isEmpty else { throw InventoryError.incomplete }
        return id
    }

    // Compare link text directly. These two root-owned macOS aliases never need traversal.
    static func systemAlias(_ path: String, owner: uid_t, destination: String) -> Bool {
        guard owner == 0 else { return false }
        switch (path, destination) {
        case ("/Applications/Safari.app", "../System/Cryptexes/App/System/Applications/Safari.app"),
             ("/Applications/Utilities/Feedback Assistant.app", "/System/Library/CoreServices/Applications/Feedback Assistant.app"):
            return true
        default: return false
        }
    }

    func installedIdentifiers(except own: URL? = nil) throws -> Set<String> {
        var installed = Set<String>()
        var stack = apps.roots
        do {
            while let directory = stack.popLast() {
                try Task.checkCancellation()
                if directory == apps.roots.last, metadata(directory) == nil, errno == ENOENT { continue }
                for child in try children(directory) {
                    try Task.checkCancellation()
                    guard let info = metadata(child) else { throw InventoryError.incomplete }
                    let type = info.st_mode & S_IFMT
                    if child.pathExtension.lowercased() == "app" {
                        if type == S_IFLNK, Self.systemAlias(child.path, owner: info.st_uid,
                            destination: try FileManager.default.destinationOfSymbolicLink(atPath: child.path)) {
                            continue
                        }
                        guard type == S_IFDIR, info.st_flags & UInt32(SF_DATALESS) == 0 else {
                            throw InventoryError.incomplete
                        }
                        if child.path != own?.path { installed.insert(try identifier(child).lowercased()) }
                    } else if type == S_IFDIR {
                        stack.append(child)
                    }
                }
            }
        } catch is CancellationError { throw CancellationError() }
        catch { throw InventoryError.incomplete }
        return installed
    }

    private func installedNamespaces() throws -> Set<String> {
        Set(try installedIdentifiers().map(namespace))
    }

    // A recent write, ambiguous path or inaccessible sibling disqualifies the whole ID.
    private func evidence(_ id: String, minimum: Int = 2) throws -> [ToolItem] {
        let cutoff = Date().addingTimeInterval(-30 * 86_400)
        var paths = [(URL, String)]()
        for (url, label, _) in apps.related(id, includeNamed: false) {
            guard directoryInfo(url.deletingLastPathComponent()) != nil else {
                if errno == ENOENT { continue }
                return []
            }
            guard let info = metadata(url) else {
                if errno == ENOENT { continue }
                return []
            }
            guard info.st_uid == getuid(), info.st_flags & UInt32(UF_HIDDEN | SF_DATALESS) == 0,
                  info.st_mode & S_IFMT == (url.hasDirectoryPath ? S_IFDIR : S_IFREG),
                  url.hasDirectoryPath || info.st_nlink == 1,
                  Double(info.st_mtimespec.tv_sec) <= cutoff.timeIntervalSince1970,
                  FileManager.default.isDeletableFile(atPath: url.path) else { return [] }
            paths.append((url, label))
        }
        // Multiple code caches in the same support directory count as a single location.
        let depth = apps.home.pathComponents.count + 1
        guard Set(paths.map { $0.0.pathComponents[depth] }).count >= minimum else { return [] }
        var items = [ToolItem]()
        for (url, label) in paths {
            guard let item = try apps.captureExtra(url, id: id, label: "\(id) · \(label)"),
                  item.modified <= cutoff, (item.bytes ?? 0) > 0 else { return [] }
            items.append(item)
        }
        return items
    }

    public func scan(ignoring ignored: IgnoreList = .init(), isKnown: @Sendable (String) -> Bool) throws -> (items: [ToolItem], skipped: Int) {
        let result = try review(ignoring: ignored, includeUnconfirmed: false, isKnown: isKnown)
        return (result.items, result.skipped)
    }

    public func review(ignoring ignored: IgnoreList = .init(), includeUnconfirmed: Bool = true,
                       isKnown: @Sendable (String) -> Bool) throws -> (items: [ToolItem], unconfirmed: [URL], skipped: Int) {
        let installed = try installedNamespaces()
        var ids = [String: [String]]()
        var reviewable = Set<String>()
        for folder in ["Caches", "Logs", "Preferences", "Application Support"] {
            let root = apps.home.appending(path: "Library/\(folder)", directoryHint: .isDirectory)
            if metadata(root) == nil, errno == ENOENT { continue }
            for entry in try children(root) {
                try Task.checkCancellation()
                if folder == "Preferences", entry.pathExtension != "plist" { continue }
                let id = (folder == "Preferences" ? entry.deletingPathExtension() : entry).lastPathComponent
                if permitted(id), !installed.contains(namespace(id)) {
                    ids[id.lowercased(), default: []].append(id)
                    if includeUnconfirmed, folder == "Preferences" || folder == "Application Support" {
                        reviewable.insert(id)
                    }
                }
            }
        }
        var items = [ToolItem]()
        var unconfirmed = [URL]()
        // A mapped folder cannot corroborate another location without the owner bundle.
        if includeUnconfirmed {
            let cutoff = Date().addingTimeInterval(-30 * 86_400)
            for cache in AdvancedStorage(home: apps.home).desktopCaches {
                try Task.checkCancellation()
                guard !installed.contains(namespace(cache.bundle)), !ignored.overlaps(cache.url),
                      let item = try apps.captureExtra(cache.url, id: cache.bundle, label: cache.label),
                      item.modified <= cutoff, !cache.running(isKnown) else { continue }
                unconfirmed.append(cache.url)
            }
        }
        var skipped = 0
        for key in ids.keys.sorted() {
            try Task.checkCancellation()
            // On case-insensitive volumes a spelling mismatch could offer the same file twice.
            guard let names = ids[key], let id = names.first, names.count >= 2 || reviewable.contains(id),
                  names.allSatisfy({ $0 == id }) else { skipped += 1; continue }
            guard !apps.related(id, includeNamed: false).contains(where: { ignored.overlaps($0.0) }) else { continue }
            if names.count == 1 {
                // A single location never produces selectable items, even for several support caches.
                let possible = try evidence(id, minimum: 1)
                guard !possible.isEmpty, !isKnown(id) else { skipped += 1; continue }
                unconfirmed += possible.map(\.url)
                continue
            }
            guard !isKnown(id) else { continue }
            let found = try evidence(id)
            guard found.count >= 2 else { skipped += 1; continue }
            items.append(contentsOf: found)
        }
        return (items, unconfirmed, skipped)
    }

    public func clean(_ items: [ToolItem], isKnown: @Sendable (String) -> Bool,
                      batch: ToolBatch = .init()) -> [ToolReceipt] {
        clean(items, isKnown: isKnown, batch: batch) { url in
            try FileManager.default.trashItem(at: url, resultingItemURL: nil)
        }
    }

    func clean(_ items: [ToolItem], isKnown: (String) -> Bool, batch: ToolBatch = .init(),
               move: (URL) throws -> Void) -> [ToolReceipt] {
        // Only our own successful moves may reduce the initial two-location evidence.
        var remaining = [String: [ToolItem]]()
        return batch.process(items) { item in
            let url = item.url
            let id = apps.extraIdentifier(url)
            do {
                guard permitted(id), apps.related(id, includeNamed: false).contains(where: { $0.0 == url }) else {
                    return ToolReceipt(item: item, failure: "This path isn’t eligible for leftover cleanup.")
                }
                let current = try evidence(id, minimum: remaining[id] == nil ? 2 : 1)
                guard current.contains(item), remaining[id] == nil || remaining[id] == current else {
                    return ToolReceipt(item: item, failure: "Leftover evidence changed. Scan again.")
                }
                try FileUseChecks.requireIdle(url, regularFile: !url.hasDirectoryPath, shouldStop: batch.shouldStop)
                guard !batch.shouldStop(), try !installedNamespaces().contains(namespace(id)), !isKnown(id), item.isCurrent() else {
                    return ToolReceipt(item: item, failure: "The app or its files may be in use or changed. Scan again.")
                }
                try FileUseChecks.checkCancellation()
                try move(url)
                remaining[id] = current.filter { $0 != item }
                return ToolReceipt(item: item, failure: nil)
            } catch let reason as FileUseFailure {
                return .held(item, reason)
            } catch {
                return ToolReceipt(item: item, failure: error.localizedDescription)
            }
        }
    }
}
