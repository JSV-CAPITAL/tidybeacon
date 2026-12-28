import Darwin
import Foundation

extension Scanner {
    func permitsExplorerFolder(_ url: URL) -> Bool {
        guard !url.path.hasPrefix("/Volumes/"), !ignored.contains(url), allowed(url),
              directoryInfo(url)?.st_uid == getuid() else { return false }
        return !url.pathComponents.dropFirst(home.pathComponents.count).contains { part in
            let name = part.lowercased()
            return name.rangeOfCharacter(from: .controlCharacters) != nil
                || ["keychains", "developer", "xcode", "caches", "logs", "cloudstorage", "mobile documents"].contains(name)
                || ["dropbox", "google drive", "onedrive", "icloud drive"].contains(where: name.hasPrefix)
                || [".app", ".photoslibrary", ".sparsebundle", ".xcarchive"].contains(where: name.hasSuffix)
        }
    }

    func permitsExplorer(_ file: FileItem) -> Bool {
        let url = file.url
        let name = url.lastPathComponent.lowercased()
        let ext = url.pathExtension.lowercased()
        let kind = SpaceCategory.file(ext)
        guard !name.hasPrefix("."), ext != "key",
              name.rangeOfCharacter(from: .controlCharacters) == nil,
              !["credentials", "passwords", "id_rsa", "id_ed25519"].contains(where: name.hasPrefix),
              kind == .documents || kind == .media || ExplorerSelection.archives.contains(ext),
              !ignored.contains(url), permitsExplorerFolder(url.deletingLastPathComponent()),
              let info = metadata(url), file.matches(info), info.st_dev == directoryInfo(home)?.st_dev,
              info.st_mode & 0o111 == 0, Downloads.isComplete(file),
              !FileManager.default.isUbiquitousItem(at: url),
              FileManager.default.isDeletableFile(atPath: url.path) else { return false }
        return true
    }
}

extension SpaceInventory {
    private var reviewer: Scanner {
        var scanner = Scanner(home: home)
        scanner.ignored = rules
        return scanner
    }

    private func includes(_ url: URL) -> Bool {
        incident == nil && (!wholeVolume || root.path == "/") && !root.path.hasPrefix("/Volumes/") &&
            url.pathComponents.starts(with: root.pathComponents)
    }

    public func canReviewFolder(_ url: URL) async -> Bool {
        includes(url) && reviewer.permitsExplorerFolder(url)
    }

    func candidate(_ entry: SpaceEntry) -> FileItem? {
        guard !entry.folder, let preview = entry.preview, includes(entry.id),
              let info = metadata(entry.id), Stamp(info) == preview.stamp,
              let file = FileItem(entry.id, info: info), file.allocated == entry.allocated,
              reviewer.permitsExplorer(file) else { return nil }
        return file
    }

    public func selectable(_ entry: SpaceEntry) async -> Bool { candidate(entry) != nil }
}

/// An inventory is never a move plan. Only individually selected, unchanged files reach confirmation.
public struct ExplorerSelection: Sendable {
    static let archives: Set<String> = ["zip", "7z", "rar", "tar", "gz", "bz2", "xz", "dmg", "pkg", "xip"]
    private var files = [URL: FileItem]()
    public private(set) var bytes: Int64 = 0
    public var count: Int { files.count }
    public var selected: [FileItem] { files.values.sorted { $0.url.path < $1.url.path } }

    public init() {}
    public func contains(_ url: URL) -> Bool { files[url] != nil }

    public mutating func remove(_ url: URL) {
        if let file = files.removeValue(forKey: url) { bytes -= file.allocated }
    }

    @discardableResult
    public mutating func select(_ entry: SpaceEntry, in inventory: SpaceInventory) -> Bool {
        guard !contains(entry.id), let file = inventory.candidate(entry),
              file.allocated >= 0, file.allocated <= Int64.max - bytes else { return false }
        files[entry.id] = file
        bytes += file.allocated
        return true
    }

    public func plan(using scanner: Scanner) throws -> TrashPlan {
        guard !files.isEmpty else { throw SpaceInventory.Failure.selection }
        for file in files.values {
            try Task.checkCancellation()
            guard scanner.permitsExplorer(file) else { throw SpaceInventory.Failure.selection }
        }
        return TrashPlan(explorer: selected, home: scanner.home)
    }
}
