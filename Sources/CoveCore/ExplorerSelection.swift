import Darwin
import Foundation

extension Scanner {
    func permitsExplorerFolder(_ url: URL) -> Bool {
        guard !url.path.hasPrefix("/Volumes/"), !ignored.contains(url), WatchedFolder.allowed(url, home: home) else { return false }
        var folder = url
        while folder.pathComponents.count > home.pathComponents.count {
            let name = folder.lastPathComponent.lowercased()
            guard !["developer", "xcode", "caches", "logs", "cloudstorage", "mobile documents",
                    "virtual machines", "parallels", "virtualbox vms"].contains(name),
                  ![".app", ".xcarchive", ".pvm", ".vmwarevm", ".utm", ".vault", ".encrypted"].contains(where: name.hasSuffix),
                  metadata(folder.appending(path: ".harness-run.json")) == nil, errno == ENOENT else { return false }
            folder.deleteLastPathComponent()
        }
        return true
    }

    func permitsExplorer(_ file: FileItem) -> Bool {
        let url = file.url
        let name = url.lastPathComponent.lowercased()
        let ext = url.pathExtension.lowercased()
        let kind = SpaceCategory.file(ext)
        guard !name.hasPrefix("."), !MalwareScanner.sensitive(url),
              name.rangeOfCharacter(from: .controlCharacters) == nil,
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

    public func reviewFolder(_ folder: URL) throws -> ExplorerFolderReview {
        try reviewFolder(folder, limit: 50_000)
    }

    func reviewFolder(_ folder: URL, limit: Int) throws -> ExplorerFolderReview {
        guard includes(folder), let base = directoryInfo(root), TrashRecovery.sameObject(stamp, base),
              reviewer.permitsExplorerFolder(folder) else { throw Failure.inaccessible }
        return try ExplorerFolderReview(folder, scanner: reviewer, limit: limit)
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

/// A scoped selection uses a fresh inventory, independent of the map's largest-files index.
public struct ExplorerFolderReview: Sendable {
    public let report: Report
    public let limited: Bool
    public let bytes: Int64
    private let checks: [URL: TrashRetry.Reference]

    fileprivate init(_ folder: URL, scanner: Scanner, limit: Int) throws {
        var report = Report(scope: .space(folder), home: scanner.home)
        let found = try scanner.walk(folder, kind: nil, report: &report, explorerLimit: limit, progress: { _, _ in })
        guard let root = report.spaceRootStamp else { throw SpaceInventory.Failure.changed }
        var checks = [URL: TrashRetry.Reference]()
        var total: Int64 = 0
        for file in found {
            try Task.checkCancellation()
            let kind = SpaceCategory.file(file.url.pathExtension.lowercased())
            guard kind == .media || kind == .documents, scanner.permitsExplorer(file),
                  let ref = TrashRetry.Reference(explorer: file, root: folder, directory: root) else {
                report.excluded += 1
                continue
            }
            guard file.allocated >= 0, file.allocated <= Int64.max - total, checks[file.url] == nil
            else { throw SpaceInventory.Failure.changed }
            checks[file.url] = ref
            report.files.append(file)
            total += file.allocated
        }
        guard let current = directoryInfo(folder), Stamp(current) == root, scanner.permitsExplorerFolder(folder)
        else { throw SpaceInventory.Failure.changed }
        report.files.sort { $0.allocated == $1.allocated ? $0.url.path < $1.url.path : $0.allocated > $1.allocated }
        try Task.checkCancellation()
        self.report = report
        limited = report.examined + report.ignored >= limit
        self.checks = checks
        bytes = total
    }

    public func adding(_ urls: Set<URL>, to prior: ExplorerSelection, using scanner: Scanner) async throws -> ExplorerSelection {
        var next = prior
        for file in report.files where urls.contains(file.url) {
            try Task.checkCancellation()
            guard let ref = checks[file.url], ref.matchesFolders(), scanner.permitsExplorer(file),
                  next.insert(file, check: ref) else { throw SpaceInventory.Failure.selection }
        }
        guard !urls.isEmpty, next.count - prior.count == urls.count, next.count <= BulkCleanup.capacity else {
            throw SpaceInventory.Failure.selection
        }
        return next
    }
}

/// An inventory is never a move plan. Only selected, unchanged files reach confirmation.
public struct ExplorerSelection: Sendable {
    static let archives: Set<String> = ["zip", "7z", "rar", "tar", "gz", "bz2", "xz", "dmg", "pkg", "xip"]
    private var files = [URL: FileItem]()
    private var checks = [URL: TrashRetry.Reference]()
    public private(set) var bytes: Int64 = 0
    public var count: Int { files.count }
    public var selected: [FileItem] { files.values.sorted { $0.url.path < $1.url.path } }

    public init() {}
    public func contains(_ url: URL) -> Bool { files[url] != nil }

    public mutating func remove(_ url: URL) {
        if let file = files.removeValue(forKey: url) {
            checks.removeValue(forKey: url)
            bytes -= file.allocated
        }
    }

    @discardableResult
    public mutating func select(_ entry: SpaceEntry, in inventory: SpaceInventory) -> Bool {
        guard let file = inventory.candidate(entry), let root = directoryInfo(inventory.root),
              TrashRecovery.sameObject(inventory.stamp, root) else { return false }
        // A whole-volume or home map must never supply a whole-volume or home retry scope.
        let parent = file.url.deletingLastPathComponent()
        let local = inventory.root.pathComponents.starts(with: inventory.home.pathComponents)
            && inventory.root.pathComponents.count > inventory.home.pathComponents.count
        let folder = local ? inventory.root : parent
        guard let info = directoryInfo(folder),
              let ref = TrashRetry.Reference(explorer: file, root: folder, directory: local ? inventory.stamp : Stamp(info)),
              ref.matchesFolders() else { return false }
        return insert(file, check: ref)
    }

    fileprivate mutating func insert(_ file: FileItem, check: TrashRetry.Reference) -> Bool {
        guard !contains(file.url), file.allocated >= 0, file.allocated <= Int64.max - bytes else { return false }
        files[file.url] = file
        checks[file.url] = check
        bytes += file.allocated
        return true
    }

    public func plan(using scanner: Scanner) throws -> TrashPlan {
        guard !files.isEmpty else { throw SpaceInventory.Failure.selection }
        for file in files.values {
            try Task.checkCancellation()
            guard checks[file.url]?.matchesFolders() == true, scanner.permitsExplorer(file)
            else { throw SpaceInventory.Failure.selection }
        }
        return TrashPlan(explorer: selected, home: scanner.home, checks: checks)
    }
}
