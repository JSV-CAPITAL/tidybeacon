import Darwin
import Foundation

public enum TrackedFolder: String, CaseIterable, Codable, Sendable {
    case downloads, xcode, docker, movies, colima, lima, runs, worktrees, ollama, lmStudio, huggingFace
    case codex, cursor, claude, gemini, chrome, slack, vscode

    public func location(in home: URL) -> URL {
        let path = switch self {
        case .downloads: "Downloads"
        case .xcode: "Library/Developer/Xcode/DerivedData"
        case .docker: "Library/Containers/com.docker.docker/Data/vms/0/data"
        case .movies: "Movies"
        case .colima: ".colima/_lima"
        case .lima: ".lima"
        case .runs: ".codex/runs"
        case .worktrees: ".codex/worktrees"
        case .ollama: ".ollama/models"
        case .lmStudio: ".lmstudio/models"
        case .huggingFace: ".cache/huggingface/hub"
        case .codex: "Library/Application Support/Codex/Cache"
        case .cursor: "Library/Application Support/Cursor/Cache"
        case .claude: "Library/Application Support/Claude/Cache"
        case .gemini: "Library/Caches/com.google.GeminiMacOS"
        case .chrome: "Library/Caches/Google/Chrome"
        case .slack: "Library/Application Support/Slack/Cache"
        case .vscode: "Library/Application Support/Code/Cache"
        }
        return home.appending(path: path, directoryHint: .isDirectory)
    }

    public func measure(home: URL, ignoring rules: IgnoreList) throws -> StorageTrend.Measurement? {
        let folder = location(in: home)
        // Active VMs can contain sockets or FIFOs. Worktrees contain Git markers.
        // Measure regular files only, with no cleanup eligibility for any of these roots.
        let environment = [Self.docker, .colima, .lima, .runs, .worktrees].contains(self)
        guard !rules.overlaps(folder), let root = directoryInfo(folder), root.st_uid == getuid(),
              root.st_dev == directoryInfo(home)?.st_dev,
              root.st_flags & UInt32(SF_DATALESS) == 0,
              let size = try (environment
                  ? AdvancedStorage.environmentBytes(folder, home: home, ignoring: rules)
                  : ToolItem.allocatedSize(folder)),
              let end = directoryInfo(folder), Stamp(end) == Stamp(root) else { return nil }
        return StorageTrend.Measurement(folder: self, date: Date(), bytes: size, root: Stamp(root))
    }
}

public struct StorageTrend: Codable, Sendable {
    public struct Point: Codable, Sendable {
        public let date: Date
        public let free: Int64
        let total: Int64

        public init?(available: Int64?, total: Int64?, date: Date = .now) {
            guard let available, let total, total > 0, (0...total).contains(available) else { return nil }
            self.date = date
            self.free = available
            self.total = total
        }
    }

    public struct Measurement: Codable, Sendable {
        public let folder: TrackedFolder
        public let date: Date
        public let bytes: Int64
        let root: Stamp

        func sameFolder(as other: Measurement) -> Bool {
            root.device == other.root.device && root.inode == other.root.inode &&
                root.birth == other.root.birth && root.birthNanos == other.root.birthNanos
        }
    }

    // A temporary increase and drop between hourly writes should still trigger an alert.
    public struct LivePeak: Sendable {
        private var peaks: [Point] = []
        public init() {}

        public mutating func observe(_ point: Point) -> Int64 {
            if let last = peaks.last, point.total != last.total || point.date < last.date { peaks.removeAll() }
            while let first = peaks.first, point.date.timeIntervalSince(first.date) > 86_400 { peaks.removeFirst() }
            while let last = peaks.last, last.free <= point.free { peaks.removeLast() }
            peaks.append(point)
            return (peaks.first?.free ?? point.free) - point.free
        }
    }

    private let version: Int
    public private(set) var points: [Point] = []
    public private(set) var measurements: [Measurement] = []
    public init() { version = 1 }

    fileprivate func valid(at now: Date) -> Bool {
        guard version == 1, points.count <= 2161, Set(points.map(\.date)).count == points.count,
              measurements.count <= 2162 * TrackedFolder.allCases.count,
              points.allSatisfy({ $0.total > 0 && $0.free >= 0 && $0.free <= $0.total && $0.total == points.last?.total }),
              measurements.allSatisfy({ $0.bytes >= 0 }) else { return false }
        return [points.map(\.date), measurements.map(\.date)].allSatisfy { dates in
            dates.allSatisfy { $0.timeIntervalSince1970 > 0 && $0 <= now } && dates == dates.sorted()
        }
    }

    public func drop(to point: Point) -> Int64 {
        let since = point.date.addingTimeInterval(-86_400)
        let peak = points.reversed().prefix { $0.date >= since }
            .filter { $0.date <= point.date && $0.total == point.total }.map(\.free).max() ?? point.free
        return max(0, peak - point.free)
    }

    public func changes(since start: Date, until end: Date) -> [TrackedFolder: Int64] {
        var first: [TrackedFolder: Measurement] = [:]
        var result: [TrackedFolder: Int64] = [:]
        for item in measurements where item.date >= start && item.date <= end {
            if let base = first[item.folder], base.sameFolder(as: item) {
                result[item.folder] = item.bytes - base.bytes
            } else {
                first[item.folder] = item
                result[item.folder] = nil
            }
        }
        return result
    }

    mutating func record(_ point: Point?, watching: Set<TrackedFolder>, measured: [Measurement], now: Date) -> Bool {
        let cutoff = now.addingTimeInterval(-90 * 86_400)
        let counts = (points.count, measurements.count)
        if let point, let last = points.last, last.total != point.total {
            points.removeAll()
            measurements.removeAll()
        }
        points.removeAll { $0.date < cutoff }
        measurements.removeAll { $0.date < cutoff || !watching.contains($0.folder) }
        var changed = counts != (points.count, measurements.count)
        if let point, point.date >= cutoff, point.date <= now,
           point.date.timeIntervalSince(points.last?.date ?? .distantPast) >= 3600 {
            points.append(point)
            changed = true
        }
        for item in measured where watching.contains(item.folder) && item.date >= cutoff && item.date <= now {
            if let index = measurements.lastIndex(where: { $0.folder == item.folder }) {
                let last = measurements[index]
                guard item.date > last.date else { continue }
                if !last.sameFolder(as: item) {
                    measurements.removeAll { $0.folder == item.folder }
                } else if item.date.timeIntervalSince(last.date) < 3600,
                          measurements.contains(where: { $0.folder == item.folder && $0.date < last.date }) {
                    // Keep the first reading so an immediate second measurement can show growth.
                    measurements.remove(at: index)
                }
            }
            measurements.append(item)
            changed = true
        }
        if !measured.isEmpty { measurements.sort { $0.date < $1.date } }
        return changed
    }
}

public actor StorageTrendStore {
    private let file: SupportFile
    private var stamp: Stamp?
    private var history: StorageTrend?

    public init(home: URL) {
        file = SupportFile(home: home, filename: "StorageTrends.json")
    }

    public func update(point: StorageTrend.Point?, watching: Set<TrackedFolder>,
                       measured: [StorageTrend.Measurement] = [], now: Date = .now) throws -> StorageTrend {
        if history == nil {
            let (stamp, data) = try file.read()
            self.stamp = stamp
            if stamp != nil {
                guard let data, let loaded = try? JSONDecoder().decode(StorageTrend.self, from: data),
                      loaded.valid(at: now) else { throw CocoaError(.fileReadCorruptFile) }
                history = loaded
            }
        }
        var next = history ?? StorageTrend()
        if next.record(point, watching: watching, measured: measured, now: now) {
            stamp = try file.write(JSONEncoder().encode(next), replacing: stamp)
        }
        history = next
        return next
    }

    public func clear() throws {
        if let stamp { try file.forget(stamp) }
        else if history == nil { throw CocoaError(.fileWriteNoPermission) }
        history = StorageTrend()
        stamp = nil
    }
}
