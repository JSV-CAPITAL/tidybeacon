import CryptoKit
import Darwin
import Foundation

public extension TrackedFolder {
    var managed: Bool {
        switch self {
        case .docker, .colima, .lima, .runs, .worktrees: true
        default: false
        }
    }

    // Validate both newly observed paths and untrusted history before reconstructing any URL.
    func acceptsResource(_ path: String) -> Bool {
        let parts = path.components(separatedBy: "/")
        guard path.utf8.count <= 280, path.rangeOfCharacter(from: .controlCharacters) == nil,
              parts.allSatisfy({ !$0.isEmpty && !$0.hasPrefix(".") }) else { return false }
        switch self {
        case .runs, .worktrees: return parts.count == 1
        case .docker: return path == "Docker.raw" || path == "Docker.qcow2"
        case .lima, .colima:
            return (parts.count == 2 && parts[0] != "_disks" && ["basedisk", "diffdisk"].contains(parts[1]))
                || (parts.count == 3 && parts[0] == "_disks" && parts[2] == "datadisk")
        default: return false
        }
    }
}

// Never turn these observations into cleanup candidates. Only save one resource name,
// its allocated bytes and stable filesystem identity, never paths inside a run or worktree.
struct EnvironmentSnapshot: Codable, Sendable {
    struct Identity: Hashable, Codable, Sendable {
        let device: dev_t
        let inode: ino_t
        let birth: Int
        let nanos: Int

        init(_ info: stat) {
            let stamp = Stamp(info)
            device = stamp.device
            inode = stamp.inode
            birth = stamp.birth
            nanos = stamp.birthNanos
        }
    }

    struct Entry: Codable, Sendable {
        let name: String
        let identity: Identity
        let bytes: Int64
    }

    static let limit = 1024
    var entries = [Entry]()
    var partial = false

    mutating func append(_ name: String, info: stat, bytes: Int64) {
        guard info.st_uid == getuid(), info.st_flags & UInt32(UF_HIDDEN | SF_DATALESS) == 0 else {
            partial = true
            return
        }
        entries.append(Entry(name: name, identity: Identity(info), bytes: bytes))
        if entries.count == 2 * Self.limit { trim() }
    }

    mutating func trim() {
        guard entries.count > Self.limit else { return }
        entries.sort { $0.bytes == $1.bytes ? $0.name < $1.name : $0.bytes > $1.bytes }
        entries.removeLast(entries.count - Self.limit)
        partial = true
    }

    func valid(for reading: StorageTrend.Measurement) -> Bool {
        guard reading.folder.managed, entries.count <= Self.limit,
              Set(entries.map(\.name)).count == entries.count,
              Set(entries.map(\.identity)).count == entries.count else { return false }
        var left = reading.bytes
        for item in entries {
            guard reading.folder.acceptsResource(item.name), item.identity.device == reading.root.device,
                  item.bytes >= 0, item.bytes <= left else { return false }
            left -= item.bytes
        }
        return true
    }
}

// The after-quit record must never contain resource names or paths.
struct BackgroundResources: Codable, Sendable {
    static let limit = 32
    // Retain a wider comparison pool until the low point is known.
    static let pool = EnvironmentSnapshot.limit
    struct Entry: Codable, Sendable {
        let id: Data
        let bytes: Int64
    }
    let folder: TrackedFolder
    let root: Stamp
    let date: Date
    private(set) var partial: Bool
    private(set) var entries: [Entry]

    static func key(_ id: EnvironmentSnapshot.Identity) -> Data {
        let value = "\(id.device):\(id.inode):\(id.birth):\(id.nanos)"
        return Data(SHA256.hash(data: Data(value.utf8)).prefix(16))
    }

    init(_ folder: TrackedFolder, root: Stamp, snapshot: EnvironmentSnapshot, date: Date, partial: Bool) {
        self.folder = folder
        self.root = root
        self.date = date
        var seen = Set<Data>()
        let sorted = snapshot.entries.sorted { $0.bytes == $1.bytes ? $0.name < $1.name : $0.bytes > $1.bytes }
        entries = sorted.prefix(Self.pool).compactMap { entry in
            let id = Self.key(entry.identity)
            guard seen.insert(id).inserted else { return nil }
            return Entry(id: id, bytes: entry.bytes)
        }
        self.partial = partial || snapshot.partial || entries.count != sorted.count
    }

    mutating func retain(_ ids: Set<Data>) {
        let count = entries.count
        entries.removeAll { !ids.contains($0.id) }
        partial = partial || entries.count != count
    }

    func valid(for inbox: AlertInbox, at endpoint: Date) -> Bool {
        inbox.detailedFolders.contains(folder) && folder.managed && inbox.folderRoots?[folder] == root &&
            (0...20).contains(date.timeIntervalSince(endpoint)) && entries.count <= Self.pool &&
            entries.allSatisfy { $0.bytes >= 0 && $0.id.count == 16 } &&
            Set(entries.map(\.id)).count == entries.count &&
            (entries.isEmpty || CleanupOutcome.total(entries.map { Optional($0.bytes) }) != nil)
    }

    // Resolve current names on demand by identity. Never enumerate files inside a run or worktree.
    func names(home: URL, ignoring rules: IgnoreList) throws -> [Data: String] {
        let base = folder.location(in: home)
        guard !rules.overlaps(base), directoryInfo(home)?.st_dev == root.device,
              let parent = directoryInfo(base), TrashRecovery.sameObject(root, parent) else { return [:] }
        let wanted = Set(entries.map(\.id))
        let directory = folder == .runs || folder == .worktrees
        var result = [Data: String]()
        var remaining = 4096
        func visit(_ url: URL, prefix: String) throws {
            let fd = open(url.path, O_DIRECTORY | O_RDONLY | O_NOFOLLOW_ANY | O_CLOEXEC)
            guard fd >= 0 else { return }
            guard let stream = fdopendir(fd) else { close(fd); return }
            defer { closedir(stream) }
            var info = stat()
            guard fstat(fd, &info) == 0, info.st_uid == getuid(), info.st_dev == root.device,
                  info.st_flags & UInt32(SF_DATALESS | UF_HIDDEN) == 0,
                  !prefix.isEmpty || TrashRecovery.sameObject(root, info) else { return }
            while remaining > 0, result.count < wanted.count, let next = readdir(stream) {
                try Task.checkCancellation()
                remaining -= 1
                let length = Int(next.pointee.d_namlen)
                let component = withUnsafeBytes(of: &next.pointee.d_name) { String(bytes: $0.prefix(length), encoding: .utf8) }
                guard let name = component, !name.hasPrefix("."), name.rangeOfCharacter(from: .controlCharacters) == nil,
                      fstatat(fd, name, &info, AT_SYMLINK_NOFOLLOW) == 0, info.st_uid == getuid(),
                      info.st_dev == root.device, info.st_flags & UInt32(SF_DATALESS | UF_HIDDEN) == 0 else { continue }
                let path = prefix + name
                if folder.acceptsResource(path), info.st_mode & S_IFMT == (directory ? S_IFDIR : S_IFREG),
                   directory || info.st_nlink == 1 {
                    let id = Self.key(.init(info))
                    if wanted.contains(id) { result[id] = path }
                } else if folder == .colima || folder == .lima, info.st_mode & S_IFMT == S_IFDIR,
                          prefix.isEmpty || prefix == "_disks/" {
                    try visit(url.appending(component: name, directoryHint: .isDirectory), prefix: path + "/")
                }
            }
        }
        try visit(base, prefix: "")
        guard directoryInfo(base).map(Stamp.init) == Stamp(parent) else { return [:] }
        return result
    }
}

public struct EnvironmentGrowth: Identifiable, Sendable {
    public let id: TrackedFolder
    public let from: Date?
    public let to: Date
    public let folderBytes: Int64
    public let folderChange: Int64?
    public let remainder: Int64?
    public let partial: Bool
    public let rows: [Row]

    public struct Row: Identifiable, Sendable {
        public enum Status: String, Sendable {
            case matched = "Compared", added = "New here", removed = "No longer here"
            case replaced = "Replaced", unknown = "No comparison"
        }
        public var id: String { name }
        public let name: String
        public let previous: Int64?
        public let current: Int64?
        public let status: Status
        public var change: Int64? {
            switch status {
            case .matched, .added, .removed: (current ?? 0) - (previous ?? 0)
            case .unknown, .replaced: nil
            }
        }
        fileprivate let entry: EnvironmentSnapshot.Entry
    }

    private let root: Stamp

    init?(_ first: StorageTrend.Measurement?, _ last: StorageTrend.Measurement) {
        guard let after = last.resources, after.valid(for: last) else { return nil }
        let prior = first.flatMap {
            $0.folder == last.folder && $0.date < last.date && $0.sameFolder(as: last)
                && $0.resources?.valid(for: $0) == true ? $0 : nil
        }
        let before = prior?.resources
        id = last.folder
        root = last.root
        from = prior?.date
        to = last.date
        folderBytes = last.bytes
        folderChange = prior.map { last.bytes - $0.bytes }
        partial = after.partial || before?.partial == true

        let old = before?.entries ?? []
        let previous = Dictionary(uniqueKeysWithValues: old.map { ($0.identity, $0) })
        let oldNames = Set(old.map(\.name))
        let identities = Set(after.entries.map(\.identity))
        let names = Set(after.entries.map(\.name))
        var changes = [Row]()
        var left = prior?.bytes ?? 0
        var right = last.bytes
        for item in after.entries {
            let earlier = previous[item.identity]
            let status: Row.Status
            if let earlier {
                status = .matched
                left -= earlier.bytes
                right -= item.bytes
            } else if oldNames.contains(item.name) {
                status = .replaced
            } else if before?.partial == false {
                status = .added
                right -= item.bytes
            } else { status = .unknown }
            changes.append(Row(name: item.name, previous: earlier?.bytes, current: item.bytes, status: status, entry: item))
        }
        if !after.partial {
            for item in old where !identities.contains(item.identity) && !names.contains(item.name) {
                changes.append(Row(name: item.name, previous: item.bytes, current: nil, status: .removed, entry: item))
                left -= item.bytes
            }
        }
        // Keep unmeasured, replaced and non-disk data separate. Never add child deltas to folder growth.
        remainder = prior == nil ? nil : right - left
        rows = changes.sorted {
            let a = $0.change ?? .min, b = $1.change ?? .min
            if a != b { return a > b }
            if $0.entry.bytes != $1.entry.bytes { return $0.entry.bytes > $1.entry.bytes }
            return $0.name < $1.name
        }
    }

    public struct Inspection: Sendable {
        public let url: URL
        public let detail: String
        public let needsReview: Bool
    }

    // The saved name alone never authorizes even a Finder reveal.
    public func inspect(_ row: Row, home: URL, ignoring rules: IgnoreList) -> Inspection? {
        let base = id.location(in: home)
        guard row.current != nil, id.acceptsResource(row.name), !rules.overlaps(base),
              let folder = directoryInfo(base), folder.st_uid == getuid(), TrashRecovery.sameObject(root, folder),
              folder.st_dev == directoryInfo(home)?.st_dev else { return nil }
        let directory = id == .runs || id == .worktrees
        let url = base.appending(path: row.name, directoryHint: directory ? .isDirectory : .notDirectory)
        guard directoryInfo(url.deletingLastPathComponent())?.st_uid == getuid(),
              let info = metadata(url),
              info.st_mode & S_IFMT == (directory ? S_IFDIR : S_IFREG),
              directory || info.st_nlink == 1, info.st_uid == getuid(),
              info.st_flags & UInt32(SF_DATALESS | UF_HIDDEN) == 0,
              EnvironmentSnapshot.Identity(info) == row.entry.identity else { return nil }
        if id == .runs {
            let status = AdvancedStorage.runDetail(url, ignoring: rules, now: .now)
            return Inspection(url: url, detail: status.detail, needsReview: status.needsReview)
        }
        return Inspection(url: url, detail: directory ? "May contain unpublished changes" : "Managed virtual disk",
                          needsReview: false)
    }
}

public extension StorageTrend {
    /// For a spike, use the exact endpoints of the folder comparison. A missing baseline
    /// must not turn the entire current size into growth.
    func environmentGrowth(_ folder: TrackedFolder, from: Date? = nil, to: Date? = nil) -> EnvironmentGrowth? {
        guard let latest = measurements.last(where: { $0.folder == folder && (to == nil || $0.date == to) })
        else { return nil }
        let first = measurements.first { $0.folder == folder && $0.resources != nil &&
            (from == nil || $0.date == from) && $0.date < latest.date }
        return EnvironmentGrowth(first, latest)
    }
}
