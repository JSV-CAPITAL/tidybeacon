import Darwin
import Foundation

public struct TrashReport: Sendable {
    public struct Item: Identifiable, Sendable {
        public let id: URL
        public let folder: Bool
        public let bytes: Int64
    }

    public struct Bin: Identifiable, Sendable {
        public let id: URL
        public let name: String
        public fileprivate(set) var items = [Item]()
        public fileprivate(set) var skipped = 0
        public fileprivate(set) var unavailable = false
        public var bytes: Int64 { items.reduce(0) { $0 + $1.bytes } }
    }

    public let bins: [Bin]
    public let incompleteVolumes: Bool
}

public struct TrashInventory: Sendable {
    private let home: URL
    private let mounts: [URL]?

    public init() {
        home = FileManager.default.homeDirectoryForCurrentUser
        mounts = nil
    }

    init(home: URL, mounts: [URL]) {
        self.home = home
        self.mounts = mounts
    }

    public func scan(ignoring ignored: IgnoreList = .init()) throws -> TrashReport {
        try Task.checkCancellation()
        let drives = mounts ?? Self.externalVolumes()
        var bins = [try inspect(home, name: "Home", path: ".Trash", ignoring: ignored)]
        for drive in drives ?? [] {
            let bin = try inspect(drive, name: drive.lastPathComponent, path: ".Trashes/\(getuid())", ignoring: ignored)
            bins.append(bin)
        }
        try Task.checkCancellation()
        return TrashReport(bins: bins, incompleteVolumes: drives == nil)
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

    private func inspect(_ base: URL, name: String, path: String, ignoring ignored: IgnoreList) throws -> TrashReport.Bin {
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
            if ignored.overlaps(url) { bin.skipped += 1; continue }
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
            bin.items.append(.init(id: url, folder: item.st_mode & S_IFMT == S_IFDIR, bytes: bytes))
        }
        bin.items.sort { $0.bytes > $1.bytes }
        return bin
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
