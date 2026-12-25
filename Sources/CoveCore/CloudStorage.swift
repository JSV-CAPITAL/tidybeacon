import Darwin
import Foundation

public struct CloudFile: Identifiable, Hashable, Sendable {
    public enum Status: Sendable { case downloaded, cloudOnly, uncertain }
    public var id: URL { url }
    public let url: URL
    public let size: Int64
    public let allocated: Int64
    public let status: Status
    public var canRelease: Bool { status == .downloaded }
    fileprivate let stamp: Stamp
}

public struct CloudReport: Sendable {
    public let folder: URL
    public let files: [CloudFile]
    public let skipped: Int
}

public struct CloudReceipt: Sendable {
    public let file: CloudFile
    public let failure: String?
}

public struct CloudStorage: Sendable {
    public let root: URL
    private let pinned: @Sendable (URL) -> Bool
    private let status: @Sendable (URL) throws -> CloudFile.Status
    private let evict: @Sendable (URL) throws -> Void

    public init() {
        self.init(root: FileManager.default.homeDirectoryForCurrentUser
            .appending(path: "Library/Mobile Documents/com~apple~CloudDocs", directoryHint: .isDirectory),
            status: Self.syncStatus, evict: { url in
                try FileManager.default.evictUbiquitousItem(at: url)
                let fresh = URL(fileURLWithPath: url.path, isDirectory: false)
                let values = try? fresh.resourceValues(forKeys: [.isUbiquitousItemKey, .ubiquitousItemDownloadingStatusKey])
                guard values?.isUbiquitousItem == true, values?.ubiquitousItemDownloadingStatus == .notDownloaded else {
                    throw CloudError.unconfirmed
                }
            })
    }

    init(root: URL, pinned: @escaping @Sendable (URL) -> Bool = CloudStorage.hasPin,
         status: @escaping @Sendable (URL) throws -> CloudFile.Status,
         evict: @escaping @Sendable (URL) throws -> Void) {
        self.root = root
        self.pinned = pinned
        self.status = status
        self.evict = evict
    }

    private enum CloudError: LocalizedError {
        case unavailable, unconfirmed
        var errorDescription: String? {
            switch self {
            case .unavailable:
                "Choose a readable folder in iCloud Drive. Check iCloud access in System Settings. Protected folders, linked locations, repositories and packages are excluded."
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

    private func safeFolder(_ folder: URL) -> dev_t? {
        guard folder.isFileURL, folder.pathComponents.starts(with: root.pathComponents),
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

    private func inspect(_ url: URL, info: stat) -> CloudFile? {
        guard info.st_mode & S_IFMT == S_IFREG, info.st_size > 0, info.st_uid == getuid(),
              info.st_nlink == 1, info.st_flags & UInt32(UF_HIDDEN | UF_IMMUTABLE | SF_IMMUTABLE) == 0,
              !url.lastPathComponent.hasPrefix(".") else { return nil }
        var state = (try? status(url)) ?? .uncertain
        if state == .downloaded, !FileItem.eligible(info) || info.st_blocks == 0 || pinned(url) {
            state = .uncertain
        }
        guard let current = metadata(url), Stamp(current) == Stamp(info) else { return nil }
        return CloudFile(url: url, size: info.st_size, allocated: state == .cloudOnly ? 0 : info.st_blocks * 512,
                         status: state, stamp: Stamp(info))
    }

    public func scan(_ folder: URL, ignoring ignored: IgnoreList = .init(),
                     progress: @Sendable (String, Int) -> Void = { _, _ in }) throws -> CloudReport {
        try Task.checkCancellation()
        if ignored.contains(folder) { return CloudReport(folder: folder, files: [], skipped: 1) }
        guard let device = safeFolder(folder) else { throw CloudError.unavailable }
        var stack = [folder]
        var files = [CloudFile]()
        var skipped = 0
        var examined = 0
        progress("Checking iCloud Drive metadata", examined)
        while let dir = stack.popLast() {
            try Task.checkCancellation()
            guard safeFolder(dir) == device, let entries = try? FileManager.default.contentsOfDirectory(
                at: dir, includingPropertiesForKeys: [], options: .skipsHiddenFiles) else {
                if dir == folder { throw CloudError.unavailable }
                skipped += 1
                continue
            }
            for url in entries {
                try Task.checkCancellation()
                if ignored.contains(url) { continue }
                examined += 1
                if examined.isMultiple(of: 128) { progress("Checking iCloud Drive metadata", examined) }
                guard let info = metadata(url), info.st_dev == device else { skipped += 1; continue }
                if info.st_mode & S_IFMT == S_IFDIR { stack.append(url) }
                else if let file = inspect(url, info: info) { files.append(file) }
                else { skipped += 1 }
            }
        }
        try Task.checkCancellation()
        files.sort { $0.allocated == $1.allocated ? $0.size > $1.size : $0.allocated > $1.allocated }
        return CloudReport(folder: folder, files: files, skipped: skipped)
    }

    public func release(_ files: [CloudFile]) -> [CloudReceipt] {
        files.map { file in
            do {
                try Task.checkCancellation()
                let dir = file.url.deletingLastPathComponent()
                guard file.canRelease, let device = safeFolder(dir),
                      let info = metadata(file.url), info.st_dev == device, Stamp(info) == file.stamp,
                      inspect(file.url, info: info) == file, safeFolder(dir) == device,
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
