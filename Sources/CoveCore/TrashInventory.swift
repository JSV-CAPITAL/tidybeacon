import Darwin
import Foundation

public struct TrashReport: Sendable {
    public struct Item: Identifiable, Sendable {
        public let id: URL
        public let folder: Bool
        public let bytes: Int64
        public let modified: Date
        public let receipt: TrashRecovery?
        public let canRestore: Bool
        let previousLocations: [TrashRecovery]
        let bin: Stamp
        let file: FileItem?

        public var canDelete: Bool { file != nil }
        public var type: String {
            if folder { return "Folder" }
            let ext = id.pathExtension
            return ext.isEmpty ? "File" : ext.uppercased()
        }

        public var canPreview: Bool {
            let ext = id.pathExtension.lowercased()
            guard ext != "key", !["credentials", "passwords", "id_rsa", "id_ed25519"].contains(where: id.lastPathComponent.lowercased().hasPrefix)
            else { return false }
            let kind = SpaceCategory.file(ext)
            return file != nil && (kind == .documents || kind == .media)
        }

        public func previewURL() -> URL? {
            guard canPreview, file?.isCurrent() == true,
                  let parent = directoryInfo(id.deletingLastPathComponent()),
                  TrashRecovery.sameObject(bin, parent) else { return nil }
            return id
        }
    }

    public enum Order: String, CaseIterable, Sendable {
        case size = "Largest", date = "Last modified", type = "File type", name = "Name"
    }

    public struct Bin: Identifiable, Sendable {
        public let id: URL
        public let name: String
        public internal(set) var items = [Item]()
        public internal(set) var skipped = 0
        public internal(set) var unavailable = false
        public var bytes: Int64 { items.reduce(0) { $0 + $1.bytes } }

        public func shown(search: String, order: Order) -> [Item] {
            let matches = items.filter { search.isEmpty || $0.id.lastPathComponent.localizedCaseInsensitiveContains(search) }
            guard order != .size else { return matches }
            return matches.sorted { a, b in
                if order == .date && a.modified != b.modified { return a.modified > b.modified }
                if order == .type && a.type != b.type { return a.type.localizedStandardCompare(b.type) == .orderedAscending }
                return a.id.lastPathComponent.localizedStandardCompare(b.id.lastPathComponent) == .orderedAscending
            }
        }
    }

    public let bins: [Bin]
    public internal(set) var cleanupID: UUID? = nil
    public let incompleteVolumes: Bool
    public var deletableBytes: Int64 {
        bins.reduce(0) { total, bin in total + bin.items.lazy.filter(\.canDelete).reduce(0) { $0 + $1.bytes } }
    }
}

public struct TrashInventory: Sendable {
    let home: URL
    private let mounts: [URL]?

    public init() {
        home = FileManager.default.homeDirectoryForCurrentUser
        mounts = nil
    }

    init(home: URL, mounts: [URL]) {
        self.home = home
        self.mounts = mounts
    }

    struct ReceiptIndex {
        private let byInode: [ino_t: [TrashRecovery]]
        private let byPath: [URL: [TrashRecovery]]

        init(_ history: ActivityHistory?) {
            let records = history?.records ?? []
            let resolved = Set(records.compactMap(\.resolvedReceiptID))
            let receipts = records.compactMap(\.recovery).filter { !resolved.contains($0.id) }
            byInode = Dictionary(grouping: receipts, by: \.ticket.file.inode)
            byPath = Dictionary(grouping: receipts, by: \.trashed)
        }

        // A rename or edit can invalidate Put Back without losing the original path’s protection.
        func previousLocations(_ url: URL, _ item: stat) -> [TrashRecovery] {
            let renamed = byInode[item.st_ino]?.filter { $0.trashed != url && TrashRecovery.sameObject($0.ticket.file, item) } ?? []
            return (byPath[url] ?? []) + renamed
        }
    }

    public func scan(ignoring ignored: IgnoreList = .init(), history: ActivityHistory? = nil) throws -> TrashReport {
        try Task.checkCancellation()
        let drives = mounts ?? Self.externalVolumes()
        var bins = [try inspect(home, name: "Home", path: ".Trash", ignoring: ignored, receipts: ReceiptIndex(history))]
        for drive in drives ?? [] {
            let bin = try inspect(drive, name: drive.lastPathComponent, path: ".Trashes/\(getuid())", ignoring: ignored)
            bins.append(bin)
        }
        try Task.checkCancellation()
        return TrashReport(bins: bins, incompleteVolumes: drives == nil)
    }

    public func scan(drive: ConnectedDrive, ignoring ignored: IgnoreList = .init()) throws -> TrashReport {
        try scanVolume(at: drive.url, ignoring: ignored) { !drive.isReadOnly && drive.isCurrent() }
    }

    func scanVolume(at url: URL, ignoring ignored: IgnoreList = .init(), current: () -> Bool) throws -> TrashReport {
        try Task.checkCancellation()
        guard current(), (mounts ?? Self.externalVolumes())?.contains(url) == true else {
            throw ConnectedDrive.EjectError.changed
        }
        let bin = try inspect(url, name: url.lastPathComponent, path: ".Trashes/\(getuid())", ignoring: ignored)
        try Task.checkCancellation()
        guard current() else { throw ConnectedDrive.EjectError.changed }
        return TrashReport(bins: [bin], incompleteVolumes: false)
    }

    // Only look up volume properties after the kernel identifies a local, browsable mount.
    private static func externalVolumes() -> [URL]? {
        var buffer: UnsafeMutablePointer<statfs>?
        let count = getmntinfo_r_np(&buffer, MNT_NOWAIT)
        guard count > 0, let buffer else { return nil }
        defer { free(buffer) }
        return UnsafeBufferPointer(start: buffer, count: Int(count)).compactMap { mount in
            guard mount.f_flags & UInt32(MNT_LOCAL | MNT_DONTBROWSE | MNT_RDONLY) == UInt32(MNT_LOCAL) else { return nil }
            let path = withUnsafeBytes(of: mount.f_mntonname) { String(bytes: $0.prefix { $0 != 0 }, encoding: .utf8) }
            guard let path, path.hasPrefix("/Volumes/") else { return nil }
            let drive = URL(filePath: path, directoryHint: .isDirectory)
            guard drive.pathComponents.count == 3,
                  let values = try? drive.resourceValues(forKeys: [.volumeIsLocalKey, .volumeIsInternalKey]),
                  values.volumeIsLocal == true, values.volumeIsInternal == false else { return nil }
            return drive
        }
    }

    private func inspect(_ base: URL, name: String, path: String, ignoring ignored: IgnoreList,
                         receipts: ReceiptIndex? = nil) throws -> TrashReport.Bin {
        let root = base.appending(path: path, directoryHint: .isDirectory)
        var bin = TrashReport.Bin(id: root, name: name)
        guard !ignored.contains(root) else { bin.skipped = 1; return bin }
        guard let volume = directoryInfo(base),
              (try? base.resourceValues(forKeys: [.volumeIsLocalKey]))?.volumeIsLocal == true else {
            bin.unavailable = true
            return bin
        }
        // Never enumerate the shared .Trashes directory or inspect other accounts' bins.
        guard let info = directoryInfo(root) else {
            bin.unavailable = errno != ENOENT
            return bin
        }
        guard info.st_uid == getuid(), info.st_dev == volume.st_dev,
              let entries = try children(root, info, skipped: &bin.skipped) else {
            bin.unavailable = true
            return bin
        }
        for (url, item) in entries {
            try Task.checkCancellation()
            let prior = receipts?.previousLocations(url, item) ?? []
            if ignored.overlaps(url) || prior.contains(where: { $0.isIgnored(by: ignored) }) { bin.skipped += 1; continue }
            let receipt = prior.first { $0.trashed == url && $0.ticket.file == Stamp(item) && $0.ticket.size == item.st_size }
            var stack = [(url, item)]
            var bytes: Int64 = 0
            while let (next, meta) = stack.popLast() {
                try Task.checkCancellation()
                if meta.st_mode & S_IFMT == S_IFDIR {
                    if let nested = try children(next, meta, skipped: &bin.skipped) {
                        stack.append(contentsOf: nested)
                    } else { bin.skipped += 1 }
                } else {
                    bytes += meta.st_blocks * 512
                }
            }
            let modified = Date(timeIntervalSince1970: Double(item.st_mtimespec.tv_sec) + Double(item.st_mtimespec.tv_nsec) / 1e9)
            let safe = !prior.contains { $0.application != nil } &&
                info.st_mode & 0o022 == 0 && item.st_mode & 0o111 == 0 &&
                !url.lastPathComponent.hasPrefix(".") && url.path.rangeOfCharacter(from: .controlCharacters) == nil &&
                !FileManager.default.isUbiquitousItem(at: url)
            bin.items.append(.init(id: url, folder: item.st_mode & S_IFMT == S_IFDIR, bytes: bytes,
                                   modified: modified, receipt: receipt, canRestore: receipt?.canRestore == true,
                                   previousLocations: prior, bin: Stamp(info),
                                   file: safe ? FileItem(url, info: item) : nil))
        }
        bin.items.sort { $0.bytes > $1.bytes }
        return bin
    }

    func uniqueEntry(matching identity: Stamp, in expectedBin: Stamp) throws -> (URL, stat)? {
        let bin = home.appending(path: ".Trash", directoryHint: .isDirectory)
        var skipped = 0
        guard let info = directoryInfo(bin), info.st_uid == getuid(), info.st_dev == identity.device,
              TrashRecovery.sameObject(expectedBin, info),
              let entries = try children(bin, info, skipped: &skipped),
              directoryInfo(bin).map(Stamp.init) == Stamp(info) else { return nil }
        let matches = entries.filter { TrashRecovery.sameObject(identity, $0.1) }
        return matches.count == 1 ? matches[0] : nil
    }

    // Pin each directory while reading names and metadata. A replaced parent cannot redirect the walk.
    private func children(_ dir: URL, _ expected: stat, skipped: inout Int) throws -> [(URL, stat)]? {
        let fd = Darwin.open(dir.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW_ANY)
        guard fd >= 0 else { return nil }
        guard let stream = fdopendir(fd) else { close(fd); return nil }
        defer { closedir(stream) }
        var current = stat()
        guard fstat(fd, &current) == 0, Stamp(expected) == Stamp(current) else { return nil }
        var result: [(URL, stat)] = []
        while true {
            try Task.checkCancellation()
            errno = 0
            guard let entry = readdir(stream) else { return errno == 0 ? result : nil }
            let count = Int(entry.pointee.d_namlen)
            let name = withUnsafeBytes(of: entry.pointee.d_name) { String(bytes: $0.prefix(count), encoding: .utf8) }
            guard let name else { skipped += 1; continue }
            if [".", "..", ".DS_Store", ".localized"].contains(name) { continue }
            var info = stat()
            guard fstatat(fd, name, &info, AT_SYMLINK_NOFOLLOW) == 0,
                  info.st_uid == getuid(), info.st_dev == expected.st_dev, info.st_flags & UInt32(SF_DATALESS) == 0,
                  info.st_mode & S_IFMT == S_IFDIR || (info.st_mode & S_IFMT == S_IFREG && info.st_nlink == 1)
            else { skipped += 1; continue }
            let hint: URL.DirectoryHint = info.st_mode & S_IFMT == S_IFDIR ? .isDirectory : .notDirectory
            result.append((dir.appending(component: name, directoryHint: hint), info))
        }
    }
}
