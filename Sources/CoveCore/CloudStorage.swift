import Darwin
import Foundation

public struct CloudFile: Identifiable, Hashable, Sendable {
    public enum Status: Sendable { case downloaded, cloudOnly, uncertain }
    public var id: URL { url }
    public let url: URL
    public let provider: CloudProvider
    public let size: Int64
    public let allocated: Int64
    public let modified: Date
    public let status: Status
    public var canRelease: Bool { provider == .iCloud && status == .downloaded }
    fileprivate let stamp: Stamp
}

public struct CloudReceipt: Sendable {
    public let file: CloudFile
    public let failure: String?
}

public struct CloudStorage: Sendable {
    public let root: URL
    private let providers: URL?
    private let pinned: @Sendable (URL) -> Bool
    private let status: @Sendable (URL) throws -> CloudFile.Status
    private let evict: @Sendable (URL) throws -> Void

    public init() {
        let library = FileManager.default.homeDirectoryForCurrentUser.appending(path: "Library", directoryHint: .isDirectory)
        self.init(root: library.appending(path: "Mobile Documents/com~apple~CloudDocs", directoryHint: .isDirectory),
            providers: library.appending(path: "CloudStorage", directoryHint: .isDirectory),
            status: Self.syncStatus, evict: { url in
                try FileManager.default.evictUbiquitousItem(at: url)
                let fresh = URL(fileURLWithPath: url.path, isDirectory: false)
                let values = try? fresh.resourceValues(forKeys: [.isUbiquitousItemKey, .ubiquitousItemDownloadingStatusKey])
                guard values?.isUbiquitousItem == true, values?.ubiquitousItemDownloadingStatus == .notDownloaded else {
                    throw CloudError.unconfirmed
                }
            })
    }

    init(root: URL, providers: URL? = nil, pinned: @escaping @Sendable (URL) -> Bool = CloudStorage.hasPin,
         status: @escaping @Sendable (URL) throws -> CloudFile.Status,
         evict: @escaping @Sendable (URL) throws -> Void) {
        self.root = root
        self.providers = providers
        self.pinned = pinned
        self.status = status
        self.evict = evict
    }

    private enum CloudError: LocalizedError {
        case unavailable, unconfirmed
        var errorDescription: String? {
            switch self {
            case .unavailable:
                "Choose a readable folder in iCloud Drive, Google Drive, Dropbox or OneDrive. Check Finder for access. Linked, protected and online-only folders are excluded."
            case .unconfirmed:
                "macOS hasn’t confirmed this file is cloud-only. Check Finder and scan again."
            }
        }
    }

    // Finder can pin an enclosing folder. Treat observed pin markers and unreadable attributes as vetoes.
    private static func hasPin(_ url: URL) -> Bool {
        url.withUnsafeFileSystemRepresentation { path in
            guard let path else { return true }
            for key in ["com.apple.fileprovider.pinned", "com.apple.fileprovider.pinned#PX"] {
                if getxattr(path, key, nil, 0, 0, XATTR_NOFOLLOW) >= 0 || errno != ENOATTR { return true }
            }
            return false
        }
    }

    static func syncStatus(_ url: URL) throws -> CloudFile.Status {
        var keys: Set<URLResourceKey> = [
            .isUbiquitousItemKey, .isPurgeableKey, .ubiquitousItemDownloadingStatusKey,
            .ubiquitousItemIsUploadedKey, .ubiquitousItemIsUploadingKey, .ubiquitousItemIsDownloadingKey,
            .ubiquitousItemHasUnresolvedConflictsKey, .ubiquitousItemIsExcludedFromSyncKey,
            .ubiquitousItemIsSharedKey, .ubiquitousItemDownloadingErrorKey, .ubiquitousItemUploadingErrorKey
        ]
        #if compiler(>=6.2)
        if #available(macOS 26, *) { keys.insert(.ubiquitousItemIsSyncPausedKey) }
        #endif
        // URL resource values can be cached on the URL returned by directory enumeration.
        let fresh = URL(fileURLWithPath: url.path, isDirectory: false)
        let values = try fresh.resourceValues(forKeys: keys)
        #if compiler(>=6.2)
        if #available(macOS 26, *), values.ubiquitousItemIsSyncPaused == true { return .uncertain }
        #endif
        guard values.isUbiquitousItem == true, values.ubiquitousItemIsExcludedFromSync != true,
              values.ubiquitousItemIsDownloading == false, values.ubiquitousItemIsUploading == false,
              values.ubiquitousItemHasUnresolvedConflicts == false,
              values.ubiquitousItemDownloadingError == nil, values.ubiquitousItemUploadingError == nil
        else { return .uncertain }
        if values.ubiquitousItemDownloadingStatus == .notDownloaded { return .cloudOnly }
        guard values.ubiquitousItemDownloadingStatus == .current, values.ubiquitousItemIsUploaded == true,
              values.isPurgeable == true, values.ubiquitousItemIsShared == false else { return .uncertain }
        return .downloaded
    }

    private func safeFolder(_ folder: URL, under root: URL) -> dev_t? {
        guard folder.isFileURL, (folder.host() ?? "").isEmpty, folder.query() == nil, folder.fragment() == nil,
              folder.pathComponents.starts(with: root.pathComponents), !folder.pathComponents.contains(".."),
              let base = metadata(root) else { return nil }
        var dir = root
        var remaining = folder.pathComponents.dropFirst(root.pathComponents.count)
        while true {
            let name = dir.lastPathComponent.lowercased()
            guard !name.hasPrefix("."), !["library", "applications", "node_modules", "deriveddata", "vendor"].contains(name),
                  let info = metadata(dir), info.st_dev == base.st_dev, info.st_uid == getuid(),
                  info.st_flags & UInt32(SF_DATALESS | UF_HIDDEN | UF_IMMUTABLE | SF_IMMUTABLE) == 0,
                  let opened = directoryInfo(dir), Stamp(opened) == Stamp(info),
                  !pinned(dir), metadata(dir.appending(path: ".git")) == nil, errno == ENOENT else { return nil }
            if !dir.pathExtension.isEmpty, (try? dir.resourceValues(forKeys: [.isPackageKey]).isPackage) != false {
                return nil
            }
            guard let next = remaining.popFirst() else { return base.st_dev }
            dir.append(component: next, directoryHint: .isDirectory)
        }
    }

    private func inspect(_ url: URL, info: stat, provider: CloudProvider) -> CloudFile? {
        guard info.st_mode & S_IFMT == S_IFREG, info.st_size > 0, info.st_uid == getuid(),
              info.st_blocks >= 0, info.st_blocks <= Int64.max / 512,
              info.st_nlink == 1, info.st_flags & UInt32(UF_HIDDEN | UF_IMMUTABLE | SF_IMMUTABLE) == 0,
              !url.lastPathComponent.hasPrefix(".") else { return nil }
        // The iCloud sync API cannot establish upload or pin state for other providers.
        var state: CloudFile.Status = .uncertain
        if info.st_flags & UInt32(SF_DATALESS) != 0 { state = .cloudOnly }
        else if provider == .iCloud { state = (try? status(url)) ?? .uncertain }
        if state == .downloaded, !FileItem.eligible(info) || info.st_blocks == 0 || pinned(url) {
            state = .uncertain
        }
        guard let current = metadata(url), Stamp(current) == Stamp(info) else { return nil }
        return CloudFile(url: url, provider: provider, size: info.st_size,
                         allocated: state == .cloudOnly ? 0 : info.st_blocks * 512,
                         modified: Date(timeIntervalSince1970: Double(info.st_mtimespec.tv_sec)),
                         status: state, stamp: Stamp(info))
    }

    private func locations(_ folder: URL?, ignoring ignored: IgnoreList, skipped: inout Int) throws -> [(URL, CloudProvider)] {
        if let folder {
            if folder.pathComponents.starts(with: root.pathComponents) { return [(root, .iCloud)] }
            guard let providers, folder.pathComponents.starts(with: providers.pathComponents),
                  let name = folder.pathComponents.dropFirst(providers.pathComponents.count).first,
                  let provider = CloudProvider.client(name) else { throw CloudError.unavailable }
            return [(providers.appending(component: name, directoryHint: .isDirectory), provider)]
        }
        var found = [(URL, CloudProvider)]()
        if !ignored.contains(root) {
            if metadata(root) != nil { found.append((root, .iCloud)) }
            else if errno != ENOENT { skipped += 1 }
        }
        guard let providers, !ignored.contains(providers) else { return found }
        guard let info = metadata(providers) else {
            if errno != ENOENT { skipped += 1 }
            return found
        }
        guard info.st_uid == getuid(), info.st_flags & UInt32(SF_DATALESS) == 0,
              let opened = directoryInfo(providers), Stamp(opened) == Stamp(info),
              let clients = try? FileManager.default.contentsOfDirectory(
                  at: providers, includingPropertiesForKeys: [], options: .skipsHiddenFiles) else {
            skipped += 1
            return found
        }
        for url in clients where !ignored.contains(url) {
            if let provider = CloudProvider.client(url.lastPathComponent) { found.append((url, provider)) }
        }
        return found
    }

    public func scan(_ folder: URL? = nil, ignoring ignored: IgnoreList = .init(),
                     progress: @Sendable (String, Int) -> Void = { _, _ in }) throws -> CloudReport {
        try Task.checkCancellation()
        var files = [CloudFile]()
        var totals = [CloudProvider: CloudTotals]()
        var total = CloudTotals()
        var first = [String: URL]()
        var copies = Set<URL>()
        var skipped = 0
        var examined = 0
        for (base, provider) in try locations(folder, ignoring: ignored, skipped: &skipped) {
            try Task.checkCancellation()
            let start = folder ?? base
            if ignored.contains(start) { skipped += 1; continue }
            guard let device = safeFolder(start, under: base) else {
                if folder != nil { throw CloudError.unavailable }
                skipped += 1
                continue
            }
            let phase = "Checking \(provider.rawValue) metadata"
            progress(phase, examined)
            var stack = [start]
            while let dir = stack.popLast() {
                try Task.checkCancellation()
                guard safeFolder(dir, under: base) == device, let entries = try? FileManager.default.contentsOfDirectory(
                    at: dir, includingPropertiesForKeys: [], options: .skipsHiddenFiles) else {
                    if dir == folder { throw CloudError.unavailable }
                    skipped += 1
                    continue
                }
                if totals[provider] == nil { totals[provider] = CloudTotals() }
                for url in entries {
                    try Task.checkCancellation()
                    if ignored.contains(url) { continue }
                    examined += 1
                    if examined.isMultiple(of: 128) { progress(phase, examined) }
                    guard let info = metadata(url), info.st_dev == device else { skipped += 1; continue }
                    if info.st_mode & S_IFMT == S_IFDIR { stack.append(url); continue }
                    guard let file = inspect(url, info: info, provider: provider),
                          file.allocated <= Int64.max - total.local, file.size <= Int64.max - total.logical
                    else { skipped += 1; continue }
                    files.append(file)
                    totals[provider]?.add(file)
                    total.add(file)
                    if file.allocated > 0 {
                        // Never open a cloud file to compare contents or suggest an automatic selection.
                        let key = "\(file.size)/\(url.lastPathComponent)"
                        if let other = first[key] { copies.insert(other); copies.insert(url) }
                        else { first[key] = url }
                    }
                }
            }
        }
        try Task.checkCancellation()
        files.sort { $0.allocated == $1.allocated ? $0.size > $1.size : $0.allocated > $1.allocated }
        return CloudReport(folder: folder, files: files, skipped: skipped, providers: totals, total: total, possibleCopies: copies)
    }

    public func release(_ files: [CloudFile]) -> [CloudReceipt] {
        files.map { file in
            do {
                try Task.checkCancellation()
                let dir = file.url.deletingLastPathComponent()
                guard file.canRelease, let device = safeFolder(dir, under: root),
                      let info = metadata(file.url), info.st_dev == device, Stamp(info) == file.stamp,
                      inspect(file.url, info: info, provider: .iCloud) == file, safeFolder(dir, under: root) == device,
                      let last = metadata(file.url), Stamp(last) == file.stamp else {
                    return CloudReceipt(file: file, failure: "The file, folder or sync status changed. Scan iCloud Drive again.")
                }
                try Task.checkCancellation()
                try evict(file.url)
                return CloudReceipt(file: file, failure: nil)
            } catch {
                return CloudReceipt(file: file, failure: error.localizedDescription)
            }
        }
    }
}
