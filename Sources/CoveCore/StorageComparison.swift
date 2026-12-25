import CryptoKit
import Darwin
import Foundation

public struct SpaceEntry: Identifiable, Sendable {
    public let id: URL
    public let folder: Bool
    public private(set) var allocated: Int64 = 0
    public private(set) var count = 0

    public static func summarize(_ files: [FileItem], in folder: URL, largest: Bool) async -> [SpaceEntry] {
        let prefix = folder.pathComponents
        var folders: [String: SpaceEntry] = [:]
        var rows: [SpaceEntry] = []
        for file in files {
            if Task.isCancelled { return [] }
            let parts = file.url.pathComponents
            guard parts.count > prefix.count, parts.starts(with: prefix) else { continue }
            if largest || parts.count == prefix.count + 1 {
                rows.append(SpaceEntry(id: file.url, folder: false, allocated: file.allocated, count: 1))
            } else {
                let name = parts[prefix.count]
                if folders[name] == nil {
                    folders[name] = SpaceEntry(id: folder.appending(component: name, directoryHint: .isDirectory), folder: true)
                }
                folders[name]?.allocated += file.allocated
                folders[name]?.count += 1
            }
        }
        if !largest {
            rows += folders.values
            rows.sort { $0.allocated > $1.allocated }
        }
        return rows
    }
}

public struct StorageComparison: Sendable {
    public struct Change: Identifiable, Sendable {
        public let id: String
        public let before: Int64
        public let current: SpaceEntry?
        public var delta: Int64 { (current?.allocated ?? 0) - before }
    }

    public struct Review: Sendable {
        public let message: String?
        public var savedName: String? { saved?.name }
        public var savedDate: Date? { saved?.date }
        public var hasBaseline: Bool { stamp != nil }
        public var canSave: Bool { current != nil }
        public fileprivate(set) var changes: [Change] = []
        public fileprivate(set) var netChange: Int64 = 0
        fileprivate let saved: Snapshot?
        fileprivate let stamp: Stamp?
        fileprivate let current: Snapshot?
    }

    fileprivate struct Snapshot: Codable, Sendable {
        let version: Int
        let name: String
        let date: Date
        let root: Data
        let rules: Data
        let entries: [String: Int64]

        var valid: Bool {
            func safe(_ name: String) -> Bool {
                !name.isEmpty && !name.hasPrefix(".") && !name.contains("/") && !name.contains("\0")
            }
            guard version == 1, safe(name), root.count == 32, rules.count == 32,
                  date.timeIntervalSince1970 > 0, date <= Date.now else { return false }
            var total: Int64 = 0
            for (name, size) in entries {
                guard safe(name), size >= 0, size <= Int64.max - total else { return false }
                total += size
            }
            return true
        }
    }

    private enum Failure: LocalizedError {
        case storage, stale, tooLarge
        var errorDescription: String? {
            switch self {
            case .storage: "Couldn’t access the baseline in DiskCove’s Application Support folder."
            case .stale: "The folder or baseline changed. Rescan before trying again."
            case .tooLarge: "There are too many items to save. Scan a smaller folder."
            }
        }
    }

    private let report: Report
    private let ignored: IgnoreList
    private let filename = "SpaceBaseline.json"
    private let limit = 16 * 1024 * 1024

    public init(report: Report, ignored: IgnoreList) {
        self.report = report
        self.ignored = ignored
    }

    // The directory's change time normally advances between scans. Birth time and inode identify it.
    private func identity(_ root: URL) -> Data? {
        guard let stamp = report.spaceRootStamp, let info = directoryInfo(root),
              stamp.device == info.st_dev, stamp.inode == info.st_ino,
              stamp.birth == info.st_birthtimespec.tv_sec, stamp.birthNanos == info.st_birthtimespec.tv_nsec else { return nil }
        let key = "\(root.path)\0\(stamp.inode):\(stamp.birth):\(stamp.birthNanos)"
        return Data(SHA256.hash(data: Data(key.utf8)))
    }

    public func review() async throws -> Review {
        let (stamp, saved) = try load()
        guard case .space(let root) = report.scope, report.skipped == 0, !ignored.contains(root),
              let identity = identity(root) else {
            return Review(message: "This scan is incomplete, ignored or no longer current. Choose a readable folder and rescan.",
                          saved: saved, stamp: stamp, current: nil)
        }
        let rows = await SpaceEntry.summarize(report.files, in: root, largest: false)
        try Task.checkCancellation()
        let rules = Data(SHA256.hash(data: Data(ignored.paths.joined(separator: "\0").utf8)))
        var entries = [String: Int64]()
        for row in rows { entries[row.id.lastPathComponent] = row.allocated }
        let current = Snapshot(version: 1, name: root.lastPathComponent, date: report.date, root: identity,
                               rules: rules, entries: entries)
        guard current.valid, entries.count == rows.count else { throw Failure.stale }
        let reason: String?
        if let saved {
            if saved.root != identity { reason = "The saved baseline belongs to a different folder." }
            else if saved.rules != rules { reason = "The Ignore List changed. Replace the baseline to start a fresh comparison." }
            else if saved.date > report.date {
                return Review(message: "The saved baseline is newer than this scan. Rescan to compare.",
                              saved: saved, stamp: stamp, current: nil)
            } else { reason = nil }
        } else {
            reason = stamp == nil ? "Save this scan, then rescan the same folder later to see where space went."
                : "The stored baseline is unreadable. Replace it or forget it."
        }
        var result = Review(message: reason, saved: saved, stamp: stamp, current: current)
        guard reason == nil, let saved else { return result }
        var previous = saved.entries
        for entry in rows {
            let name = entry.id.lastPathComponent
            let old = previous.removeValue(forKey: name) ?? 0
            if entry.allocated != old { result.changes.append(Change(id: name, before: old, current: entry)) }
        }
        for (name, old) in previous where old > 0 {
            result.changes.append(Change(id: name, before: old, current: nil))
        }
        result.netChange = entries.values.reduce(0, +) - saved.entries.values.reduce(0, +)
        result.changes.sort { abs($0.delta) > abs($1.delta) }
        return result
    }

    // Resolve the directory once. Subsequent operations only address fixed names inside that directory.
    private func directory(create: Bool) throws -> Int32? {
        let support = report.home.appending(path: "Library/Application Support")
        let parent = Darwin.open(support.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
        guard parent >= 0 else { throw Failure.storage }
        defer { close(parent) }
        if create, mkdirat(parent, "DiskCove", 0o700) != 0, errno != EEXIST { throw Failure.storage }
        let fd = openat(parent, "DiskCove", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        if fd < 0 && errno == ENOENT && !create { return nil }
        var info = stat()
        guard fd >= 0, fstat(fd, &info) == 0, info.st_uid == getuid(), info.st_mode & 0o022 == 0 else {
            if fd >= 0 { close(fd) }
            throw Failure.storage
        }
        return fd
    }

    private func existing(_ fd: Int32) throws -> stat? {
        var info = stat()
        if fstatat(fd, filename, &info, AT_SYMLINK_NOFOLLOW) != 0 {
            if errno == ENOENT { return nil }
            throw Failure.storage
        }
        guard info.st_mode & S_IFMT == S_IFREG, info.st_uid == getuid(), info.st_nlink == 1 else { throw Failure.storage }
        return info
    }

    private func load() throws -> (Stamp?, Snapshot?) {
        guard let fd = try directory(create: false) else { return (nil, nil) }
        defer { close(fd) }
        guard let info = try existing(fd) else { return (nil, nil) }
        let stamp = Stamp(info)
        guard info.st_size > 0, info.st_size <= limit else { return (stamp, nil) }
        let file = openat(fd, filename, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard file >= 0 else { throw Failure.storage }
        let handle = FileHandle(fileDescriptor: file, closeOnDealloc: true)
        defer { try? handle.close() }
        var opened = stat()
        guard fstat(file, &opened) == 0, Stamp(opened) == stamp,
              let data = try handle.read(upToCount: Int(info.st_size)), data.count == info.st_size else { throw Failure.stale }
        let snapshot = try? JSONDecoder().decode(Snapshot.self, from: data)
        return (stamp, snapshot?.valid == true ? snapshot : nil)
    }

    public func save(_ review: Review) async throws {
        guard let current = review.current, case .space(let root) = report.scope, current.root == identity(root),
              current.date == report.date else { throw Failure.stale }
        let data = try JSONEncoder().encode(current)
        guard data.count <= limit else { throw Failure.tooLarge }
        guard let fd = try directory(create: true) else { throw Failure.storage }
        defer { close(fd) }
        let temporary = UUID().uuidString
        let file = openat(fd, temporary, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        guard file >= 0 else { throw Failure.storage }
        defer { unlinkat(fd, temporary, 0) }
        let handle = FileHandle(fileDescriptor: file, closeOnDealloc: true)
        try handle.write(contentsOf: data)
        try handle.close()
        try Task.checkCancellation()
        guard try existing(fd).map(Stamp.init) == review.stamp else { throw Failure.stale }
        let flags = review.stamp == nil ? UInt32(RENAME_EXCL) : 0
        guard renameatx_np(fd, temporary, fd, filename, flags) == 0 else { throw Failure.storage }
    }

    public func forget(_ review: Review) async throws {
        guard let stamp = review.stamp, let fd = try directory(create: false) else { throw Failure.stale }
        defer { close(fd) }
        guard try existing(fd).map(Stamp.init) == stamp else { throw Failure.stale }
        guard unlinkat(fd, filename, 0) == 0 else { throw Failure.storage }
    }
}
