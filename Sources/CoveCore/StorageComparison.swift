import CryptoKit
import Foundation

public struct SpaceEntry: Identifiable, Sendable {
    public let id: URL
    public let folder: Bool
    public private(set) var allocated: Int64 = 0
    public private(set) var count = 0
    var preview: SpacePreview?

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
    public static let historyLimit = 8
    private static let totalLimit = 32

    public struct Change: Identifiable, Sendable {
        public let id: String
        public let before: Int64
        public let current: SpaceEntry?
        public var delta: Int64 { (current?.allocated ?? 0) - before }
    }

    public struct Review: Sendable {
        public let message: String?
        public fileprivate(set) var incidentNote: String?
        public var savedName: String? { saved?.name }
        public var savedDate: Date? { saved?.date }
        public var hasBaseline: Bool { saved != nil || damaged }
        public var canSave: Bool { current != nil && !damaged }
        public var dates: [Date] { history.map(\.date) }
        public var hasNested: Bool { saved?.nested != nil }
        public var nestedLimited: Bool { saved?.limited == true || current?.limited == true }
        public fileprivate(set) var changes: [Change] = []
        public fileprivate(set) var nestedChanges: [Change] = []
        public fileprivate(set) var changedParents = Set<String>()
        public fileprivate(set) var netChange: Int64 = 0
        public fileprivate(set) var damaged = false
        fileprivate var history = [Snapshot]()
        fileprivate var other = [Snapshot]()
        fileprivate let saved: Snapshot?
        fileprivate let stamp: Stamp?
        fileprivate var current: Snapshot?
    }

    fileprivate struct Snapshot: Codable, Sendable {
        let version: Int
        let name: String
        let date: Date
        let root: Data
        let rules: Data
        let entries: [String: Int64]
        var location: Data?
        var nested: [String: Int64]?
        var limited: Bool?

        var valid: Bool {
            func safe(_ name: String) -> Bool {
                !name.isEmpty && name != "." && name != ".." && (version == 2 || !name.hasPrefix(".")) &&
                    !name.contains("/") && !name.contains("\0")
            }
            guard (1...2).contains(version), safe(name), root.count == 32, rules.count == 32,
                  location == nil || location?.count == 32,
                  date.timeIntervalSince1970 > 0, date <= Date.now else { return false }
            var total: Int64 = 0
            for (name, size) in entries {
                guard safe(name), size >= 0, size <= Int64.max - total else { return false }
                total += size
            }
            if let nested {
                guard version == 2, nested.count <= SpaceInventory.folderLimit else { return false }
                for (path, size) in nested {
                    let parts = path.split(separator: "/", omittingEmptySubsequences: false)
                    guard (2...SpaceInventory.folderDepth).contains(parts.count),
                          parts.allSatisfy({ safe(String($0)) }),
                          let top = entries[String(parts[0])], size >= 0, size <= top else { return false }
                }
            }
            return true
        }
    }

    private enum Failure: LocalizedError {
        case storage, stale, tooLarge
        var errorDescription: String? {
            switch self {
            case .storage: "Couldn’t access the baseline in TidyBeacon’s Application Support folder."
            case .stale: "The folder or baseline changed. Rescan before trying again."
            case .tooLarge: "There are too many items to save. Scan a smaller folder."
            }
        }
    }

    private let report: Report
    private let ignored: IgnoreList
    private let inventory: SpaceInventory?
    public var wholeVolume: Bool { inventory?.wholeVolume == true }

    public init(report: Report, ignored: IgnoreList) {
        self.report = report
        self.ignored = ignored
        inventory = nil
    }

    public init(inventory: SpaceInventory) {
        self.inventory = inventory
        ignored = inventory.rules
        report = Report(scope: .space(inventory.root), home: inventory.home, spaceRootStamp: inventory.stamp,
                        date: inventory.date)
    }

    // The directory's change time normally advances between scans. Birth time and inode identify it.
    private func identity(_ root: URL, legacy: Bool = false) -> Data? {
        guard let stamp = report.spaceRootStamp, let info = directoryInfo(root),
              stamp.device == info.st_dev, stamp.inode == info.st_ino,
              stamp.birth == info.st_birthtimespec.tv_sec, stamp.birthNanos == info.st_birthtimespec.tv_nsec else { return nil }
        var key = "\(root.path)\0\(stamp.inode):\(stamp.birth):\(stamp.birthNanos)"
        if let inventory, !legacy {
            let current = try? URL(filePath: root.path).resourceValues(forKeys: [.volumeUUIDStringKey])
            guard current?.volumeUUIDString == inventory.volumeID else { return nil }
            key += "\0\(inventory.volumeID ?? "")"
        }
        return Data(SHA256.hash(data: Data(key.utf8)))
    }

    private func history(_ data: Data?) -> [Snapshot]? {
        guard let data else { return nil }
        let decoder = JSONDecoder()
        if let single = try? decoder.decode(Snapshot.self, from: data), single.valid { return [single] }
        guard let list = try? decoder.decode([Snapshot].self, from: data),
              (1...Self.totalLimit).contains(list.count), list.allSatisfy(\.valid) else { return nil }
        return list.sorted { $0.date > $1.date }
    }

    public func review(comparingTo date: Date? = nil) async throws -> Review {
        if wholeVolume, inventory?.volumeID?.isEmpty != false {
            return Review(message: "This drive has no stable identifier. Choose a folder to compare instead.",
                          saved: nil, stamp: nil, current: nil)
        }
        let (stamp, data) = try baseline { try $0.read() }
        guard case .space(let root) = report.scope else { throw Failure.stale }
        let location = Data(SHA256.hash(data: Data(root.path.utf8)))
        let id = identity(root)
        let prior = history(data)
        if stamp != nil && prior == nil {
            return Review(message: "The saved size history is unreadable. Forget this history to start over.",
                          damaged: true, saved: nil, stamp: stamp)
        }
        // A legacy folder snapshot has only the original directory fingerprint.
        let legacy = prior?.contains { $0.version == 1 && $0.location == nil } == true ? identity(root, legacy: true) : nil
        func matches(_ snapshot: Snapshot) -> Bool {
            wholeVolume || snapshot.location == location ||
                (snapshot.location == nil && snapshot.root == (snapshot.version == 1 ? legacy : id))
        }
        let here = (prior ?? []).filter(matches)
        let other = (prior ?? []).filter { !matches($0) }
        guard Set(here.map(\.date)).count == here.count else { throw Failure.stale }
        var saved = here.first { $0.date == date } ?? here.first
        func unavailable(_ message: String) -> Review {
            Review(message: message, history: here, other: other, saved: saved, stamp: stamp)
        }
        guard report.skipped == 0, !ignored.contains(root), let identity = id else {
            return unavailable("This scan is incomplete, ignored or no longer current. Choose a readable folder and rescan.")
        }
        if let latest = here.first, latest.date > report.date {
            return unavailable("The saved baseline is newer than this scan. Rescan to compare.")
        }
        let rows: [SpaceEntry]
        var coverage = ignored.paths
        if let inventory {
            guard inventory.skipped == inventory.missing.count, wholeVolume || inventory.skipped == 0 else {
                return unavailable("Some locations were inaccessible. Choose a smaller readable folder for comparison.")
            }
            // A volume normally contains protected locations. Only compare equally covered scans.
            coverage += ["Skipped"] + inventory.missing
            rows = await inventory.entries(in: root, largest: false)
        } else {
            rows = await SpaceEntry.summarize(report.files, in: root, largest: false)
        }
        try Task.checkCancellation()
        let rules = Data(SHA256.hash(data: Data(coverage.joined(separator: "\0").utf8)))
        var entries = [String: Int64]()
        for row in rows { entries[row.id.lastPathComponent] = row.allocated }
        let current = Snapshot(version: inventory == nil ? 1 : 2, name: inventory?.name ?? root.lastPathComponent,
                               date: report.date, root: identity,
                               rules: rules, entries: entries, location: location,
                               nested: inventory?.nestedFolders.mapValues(\.allocated), limited: inventory?.nestedLimited)
        guard current.valid, entries.count == rows.count else { throw Failure.stale }
        let incident = inventory?.incident
        if let incident, date == nil {
            // A newer snapshot may cover a different folder or different exclusions.
            saved = here.first {
                $0.date <= incident.start.date && $0.version == current.version &&
                    $0.root == current.root && $0.rules == current.rules
            } ?? here.first
        }
        let reason: String?
        if let saved {
            if saved.version != current.version { reason = "Scan coverage changed in this version. Save a new baseline." }
            else if saved.root != identity { reason = "The saved baseline belongs to a different location." }
            else if saved.rules != rules { reason = "Access or the Ignore List changed. Save a new baseline with matching coverage." }
            else if let incident, saved.date > incident.start.date {
                reason = "This baseline was saved after the drop began. Choose an earlier date or keep this scan for a future comparison."
            }
            else { reason = nil }
        } else if incident != nil {
            reason = "No baseline for this location predates the drop. Save this scan to compare with a future one."
        } else {
            reason = "Save this scan, then rescan the same location later to see where space went."
        }
        var result = Review(message: reason, history: here, other: other, saved: saved, stamp: stamp, current: current)
        guard reason == nil, let saved else { return result }
        if incident != nil {
            result.incidentNote = "Changes from the selected baseline through \(report.date.formatted(date: .abbreviated, time: .standard)) can extend beyond this drop. They cannot prove its cause and are excluded from the loss estimate."
        }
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
        if var old = saved.nested, let inventory {
            // Missing from a capped ranking does not establish a zero-byte size.
            for (path, entry) in inventory.nestedFolders {
                try Task.checkCancellation()
                let before = old.removeValue(forKey: path)
                if before == nil && saved.limited == true { continue }
                if (before ?? 0) != entry.allocated {
                    result.nestedChanges.append(Change(id: path, before: before ?? 0, current: entry))
                }
            }
            if !inventory.nestedLimited {
                for (path, bytes) in old where bytes > 0 {
                    result.nestedChanges.append(Change(id: path, before: bytes, current: nil))
                }
            }
            result.nestedChanges.sort { abs($0.delta) > abs($1.delta) }
            for change in result.nestedChanges {
                var components = change.id.split(separator: "/")
                while components.count > 1 {
                    components.removeLast()
                    result.changedParents.insert(components.joined(separator: "/"))
                }
            }
        }
        return result
    }

    private func baseline<T>(_ operation: (SupportFile) throws -> T) throws -> T {
        var filename = "SpaceBaseline.json"
        if wholeVolume {
            guard let id = inventory?.volumeID, !id.isEmpty else { throw Failure.storage }
            let key = SHA256.hash(data: Data(id.utf8)).map { String(format: "%02x", $0) }.joined()
            filename = "SpaceBaseline-\(key).json"
        }
        do { return try operation(SupportFile(home: report.home, filename: filename)) }
        catch SupportFile.Failure.storage { throw Failure.storage }
        catch SupportFile.Failure.stale { throw Failure.stale }
        catch SupportFile.Failure.tooLarge { throw Failure.tooLarge }
    }

    private func persist(_ snapshots: [Snapshot], replacing stamp: Stamp?) throws {
        if snapshots.isEmpty {
            guard let stamp else { throw Failure.stale }
            try baseline { try $0.forget(stamp) }
            return
        }
        let list = snapshots.sorted { $0.date > $1.date }
        let encoder = JSONEncoder()
        let data = list.count == 1 ? try encoder.encode(list[0]) : try encoder.encode(list)
        _ = try baseline { try $0.write(data, replacing: stamp) }
    }

    public func save(_ review: Review, includingNested: Bool = false) async throws {
        guard var current = review.current, case .space(let root) = report.scope, current.root == identity(root),
              current.date == report.date else { throw Failure.stale }
        if !includingNested { current.nested = nil; current.limited = nil }
        let here = review.history.filter { $0.date != current.date }.prefix(Self.historyLimit - 1)
        let older = (Array(here) + review.other).sorted { $0.date > $1.date }
        try persist([current] + Array(older.prefix(Self.totalLimit - 1)), replacing: review.stamp)
    }

    public func forget(_ review: Review, onlySelected: Bool = false) async throws {
        guard review.hasBaseline, let stamp = review.stamp else { throw Failure.stale }
        let remaining = onlySelected ? review.history.filter { $0.date != review.savedDate } : []
        try persist(remaining + review.other, replacing: stamp)
    }
}
