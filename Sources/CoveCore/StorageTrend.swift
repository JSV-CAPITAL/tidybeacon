import Darwin
import Foundation

public enum TrackedFolder: RawRepresentable, Hashable, Codable, Sendable {
    case downloads, xcode, docker, movies, colima, lima, runs, worktrees, ollama, lmStudio, huggingFace
    case codex, cursor, claude, gemini, chrome, slack, vscode
    case custom(String)

    public static let presets: [Self] = [.downloads, .xcode, .docker, .movies, .colima, .lima, .runs, .worktrees,
        .ollama, .lmStudio, .huggingFace, .codex, .cursor, .claude, .gemini, .chrome, .slack, .vscode]
    public static let customLimit = 8

    // Preserve the original string identifiers in preferences and version 1 history.
    public var rawValue: String {
        if case .custom(let path) = self { return "folder:" + path }
        return String(describing: self)
    }

    public init?(rawValue: String) {
        if let preset = Self.presets.first(where: { $0.rawValue == rawValue }) {
            self = preset
        } else {
            guard rawValue.hasPrefix("folder:") else { return nil }
            let path = String(rawValue.dropFirst("folder:".count))
            guard Self.valid(path) else { return nil }
            self = .custom(path)
        }
    }

    public init(from decoder: Decoder) throws {
        let value = try decoder.singleValueContainer()
        guard let folder = try Self(rawValue: value.decode(String.self)) else {
            throw DecodingError.dataCorruptedError(in: value, debugDescription: "Invalid storage folder")
        }
        self = folder
    }

    public func encode(to encoder: Encoder) throws {
        var value = encoder.singleValueContainer()
        try value.encode(rawValue)
    }

    private static func valid(_ path: String) -> Bool {
        guard path.utf8.count <= 240, path.rangeOfCharacter(from: .controlCharacters) == nil else { return false }
        return path.components(separatedBy: "/").allSatisfy { part in
            let lower = part.lowercased()
            return !part.isEmpty && !part.hasPrefix(".") && lower != "icloud drive" &&
                !["dropbox", "onedrive", "googledrive", "google drive"].contains(where: lower.hasPrefix)
        }
    }

    public init?(folder: URL, home: URL, ignoring rules: IgnoreList) {
        let path = folder.pathComponents.dropFirst(home.pathComponents.count).joined(separator: "/")
        guard Self.valid(path), !rules.overlaps(folder), Scanner(home: home).allowed(folder),
              directoryInfo(folder)?.st_uid == getuid() else { return nil }
        self = Self.presets.first(where: { $0.location(in: home).path == folder.path }) ?? .custom(path)
    }

    public func overlaps(_ others: Set<Self>, home: URL) -> Bool {
        let paths = others.map { $0.location(in: home).path }
        return IgnoreList(paths: paths).overlaps(location(in: home))
    }

    public static func restore(_ keys: [String], home: URL) -> Set<Self> {
        var result = Set<Self>()
        for key in keys {
            guard let folder = Self(rawValue: key), !folder.overlaps(result, home: home) else { continue }
            if case .custom = folder, result.subtracting(presets).count >= customLimit { continue }
            result.insert(folder)
        }
        return result
    }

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
        case .custom(let path): path
        }
        return home.appending(path: path, directoryHint: .isDirectory)
    }

    public func measure(home: URL, ignoring rules: IgnoreList, includeResources: Bool = false,
                        matching history: StorageTrend? = nil) throws -> StorageTrend.Measurement? {
        let folder = location(in: home)
        if case .custom = self, Self(folder: folder, home: home, ignoring: rules) != self { return nil }
        // Active VMs can contain sockets or FIFOs. Worktrees contain Git markers.
        // Measure regular files only, with no cleanup eligibility for any of these roots.
        guard !rules.overlaps(folder), let root = directoryInfo(folder), root.st_uid == getuid(),
              root.st_dev == directoryInfo(home)?.st_dev, root.st_flags & UInt32(SF_DATALESS) == 0 else { return nil }
        if let history {
            guard let prior = history.measurements.last(where: { $0.folder == self }),
                  TrashRecovery.sameObject(prior.root, root) else { return nil }
        }
        let started = Date()
        let size: Int64
        var resources: EnvironmentSnapshot?
        if managed && includeResources {
            let report = try? SpaceInventory(folder, home: home, rules: rules, detailBudget: 0, tracking: self) { _, _ in }
            try Task.checkCancellation()
            guard let report, report.skipped == 0, report.ignored == 0, report.protected == 0,
                  report.stamp == Stamp(root) else { return nil }
            size = report.measured
            resources = report.resources
        } else if managed || !Self.presets.contains(self) {
            guard let bytes = try AdvancedStorage.environmentBytes(folder, home: home, ignoring: rules) else { return nil }
            size = bytes
        } else {
            guard let bytes = try ToolItem.allocatedSize(folder) else { return nil }
            size = bytes
        }
        guard let end = directoryInfo(folder), Stamp(end) == Stamp(root) else { return nil }
        let reading = StorageTrend.Measurement(folder: self, date: Date(), bytes: size, root: Stamp(root),
                                               resources: resources, started: started)
        guard started <= reading.date else { return nil }
        return resources?.valid(for: reading) == false ? nil : reading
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
        var resources: EnvironmentSnapshot? = nil
        // Older measurements recorded only the end of traversal.
        var started: Date? = nil

        func sameFolder(as other: Measurement) -> Bool {
            root.device == other.root.device && root.inode == other.root.inode &&
                root.birth == other.root.birth && root.birthNanos == other.root.birthNanos
        }
    }

    // A temporary increase and drop between hourly writes should still trigger an alert.
    public struct LivePeak: Sendable {
        private var peaks: [Point] = []
        public var highest: Point? { peaks.first }
        private let interval: TimeInterval
        public init(interval: TimeInterval = 86_400) { self.interval = interval }

        @discardableResult
        public mutating func observe(_ point: Point) -> Int64 {
            if let last = peaks.last, point.total != last.total || point.date < last.date { peaks.removeAll() }
            while let first = peaks.first, point.date.timeIntervalSince(first.date) > interval { peaks.removeFirst() }
            while let last = peaks.last, last.free <= point.free { peaks.removeLast() }
            peaks.append(point)
            return (peaks.first?.free ?? point.free) - point.free
        }
    }

    private let version: Int
    public private(set) var points: [Point] = []
    public private(set) var measurements: [Measurement] = []
    // Optional so existing version 1 archives decode without migration.
    private var rapidChecks: [RapidCheck]?
    public init() { version = 1 }

    public struct RapidCheck: Codable, Sendable {
        public let since: Date
        public let date: Date
        public let before: Int64
        public let after: Int64
        public let compared: Int?
        public let largest: Increase?

        public struct Increase: Codable, Sendable {
            public enum Area: String, Codable, Sendable {
                case downloads = "Downloads", movies = "Movies", xcode = "Xcode"
                case managed = "Managed storage", models = "Local models", caches = "App caches", custom = "Custom folder"
            }
            public let area: Area
            public let from: Date
            public let to: Date
            public let bytes: Int64
        }

        public init(_ warning: Pace.Warning, report: StorageInvestigation? = nil) {
            since = warning.since
            date = warning.date
            before = warning.start.free
            after = before - warning.drop
            let comparable = report?.items.filter { $0.previous != nil }
            compared = comparable?.count
            guard let item = comparable?.max(by: { ($0.growth ?? 0) < ($1.growth ?? 0) }),
                  let previous = item.previous, let delta = item.growth, delta > 0 else { largest = nil; return }
            let area: Increase.Area = switch item.id {
            case .downloads: .downloads
            case .movies: .movies
            case .xcode: .xcode
            case .runs, .worktrees, .lima, .colima, .docker: .managed
            case .ollama, .huggingFace, .lmStudio: .models
            case .custom: .custom
            default: .caches
            }
            largest = Increase(area: area, from: previous.date, to: item.reading.date, bytes: delta)
        }

        fileprivate var valid: Bool {
            guard since.timeIntervalSince1970 > 0, (60...180).contains(date.timeIntervalSince(since)),
                  before > after, after >= 0,
                  (0...(TrackedFolder.presets.count + TrackedFolder.customLimit)).contains(compared ?? 0) else { return false }
            guard let largest else { return true }
            return (compared ?? 0) > 0 && largest.from.timeIntervalSince1970 > 0 &&
                largest.from < largest.to && largest.bytes > 0
        }
    }

    public func recentRapidChecks(at now: Date = .now) -> [RapidCheck] {
        (rapidChecks ?? []).filter { $0.valid && (0...604_800).contains(now.timeIntervalSince($0.date)) }
    }

    fileprivate mutating func updateRapidChecks(_ check: RapidCheck?, clear: Bool, now: Date) -> Bool {
        var recent = clear ? [] : recentRapidChecks(at: now)
        if !clear, let check, check.valid, (0...604_800).contains(now.timeIntervalSince(check.date)) {
            recent.removeAll { $0.date == check.date }
            recent.insert(check, at: 0)
        }
        guard check != nil || recent.count != (rapidChecks?.count ?? 0) else { return false }
        rapidChecks = recent.isEmpty ? nil : Array(recent.prefix(8))
        return true
    }

    fileprivate func valid(at now: Date) -> Bool {
        guard version == 1, points.count <= 2161, Set(points.map(\.date)).count == points.count,
              (rapidChecks?.count ?? 0) <= 8, Set(rapidChecks?.map(\.date) ?? []).count == (rapidChecks?.count ?? 0),
              measurements.count <= 2162 * (TrackedFolder.presets.count + TrackedFolder.customLimit),
              points.allSatisfy({ $0.total > 0 && $0.free >= 0 && $0.free <= $0.total && $0.total == points.last?.total }),
              measurements.allSatisfy({ $0.bytes >= 0 && $0.resources?.valid(for: $0) != false }) else { return false }
        return [points.map(\.date), measurements.map(\.date)].allSatisfy { dates in
            dates.allSatisfy { $0.timeIntervalSince1970 > 0 && $0 <= now } && dates == dates.sorted()
        }
    }

    private func peak(to point: Point, live: Point?) -> Point {
        let since = point.date.addingTimeInterval(-86_400)
        var best = point
        if let live, live.total == point.total, (since...point.date).contains(live.date), live.free > best.free {
            best = live
        }
        for item in points.reversed() {
            if item.date < since { break }
            guard item.total == point.total, item.date <= point.date else { continue }
            if item.free > best.free || (item.free == best.free && item.date > best.date) { best = item }
        }
        return best
    }

    public func drop(to point: Point) -> Int64 {
        peak(to: point, live: nil).free - point.free
    }

    public struct Growth: Sendable {
        public struct Increase: Sendable {
            public let folder: TrackedFolder
            public let from: Date
            public let to: Date
            public let bytes: Int64
        }
        public struct Pattern: Sendable {
            public let folder: TrackedFolder?
            public let days: Int
            public let growingDays: Int
            public let bytes: Int64
        }
        public let recurring: [Pattern]
        public let lastHour: Int64
        public let since: Date
        public let drop: Int64
        public let increases: [Increase]
        public let reductions: Int64
        public var unexplained: Int64 {
            guard let raised = CleanupOutcome.total(increases.map(\.bytes)) else { return drop }
            return max(0, drop - max(0, raised - reductions))
        }
    }

    // Compare non-overlapping daily intervals. Missing a day breaks the sequence.
    private func patterns(to point: Point, threshold: Int64, tracking: Set<TrackedFolder>) -> [Growth.Pattern] {
        typealias Reading = (date: Date, used: Int64)
        var patterns = [Growth.Pattern]()
        let earliest = point.date.addingTimeInterval(-7 * 86_400 - 6 * 3600)
        func evaluate(_ readings: [Reading], folder: TrackedFolder?) {
            guard let end = readings.first, point.date.timeIntervalSince(end.date) <= 6 * 3600 else { return }
            var recent = end
            var days = 0, growing = 0
            for day in 1...7 {
                let target = end.date.addingTimeInterval(-86_400 * Double(day))
                guard let prior = readings.first(where: { $0.date <= target }),
                      target.timeIntervalSince(prior.date) <= 6 * 3600 else { break }
                if recent.used - prior.used >= max(1, threshold / 10) { growing += 1 }
                days += 1
                recent = prior
            }
            let net = end.used - recent.used
            guard growing >= 3, net >= threshold else { return }
            patterns.append(.init(folder: folder, days: days, growingDays: growing, bytes: net))
        }
        var usage: [Reading] = [(point.date, point.total - point.free)]
        for prior in points.reversed() {
            if prior.date < earliest || prior.total != point.total { break }
            if prior.date < point.date { usage.append((prior.date, prior.total - prior.free)) }
        }
        evaluate(usage, folder: nil)
        if !tracking.isEmpty {
            let recent = measurements.reversed().prefix(while: { $0.date >= earliest })
            let groups = Dictionary(grouping: recent.filter { tracking.contains($0.folder) && $0.date <= point.date }, by: \.folder)
            for (folder, readings) in groups {
                guard let latest = readings.first else { continue }
                evaluate(readings.prefix { $0.sameFolder(as: latest) }.map { ($0.date, $0.bytes) }, folder: folder)
            }
        }
        return patterns.sorted {
            $0.bytes == $1.bytes ? ($0.folder?.rawValue ?? "") < ($1.folder?.rawValue ?? "") : $0.bytes > $1.bytes
        }
    }

    /// Include the last folder sample before a drop only within one normal measurement interval.
    public func growth(to point: Point, live: Point?, threshold: Int64, tracking: Set<TrackedFolder>,
                       hourlyPeak: Point? = nil) -> Growth? {
        guard threshold > 0 else { return nil }
        let hour = point.date.addingTimeInterval(-3600)
        let peakInHour = [hourlyPeak, points.last, live].compactMap { $0 }.filter {
            $0.total == point.total && (hour...point.date).contains($0.date)
        }.max { $0.free < $1.free }
        let lastHour = max(0, (peakInHour?.free ?? point.free) - point.free)
        var high = peak(to: point, live: live)
        if let peakInHour, peakInHour.free > high.free { high = peakInHour }
        let drop = high.free - point.free
        let day = point.date.addingTimeInterval(-86_400)
        let since = drop >= threshold ? high.date : day
        let earliest = max(day, since.addingTimeInterval(-6 * 3600))
        var base = [TrackedFolder: Measurement]()
        var latest = [TrackedFolder: Measurement]()
        for item in measurements.reversed() {
            if item.date < earliest { break }
            guard tracking.contains(item.folder), item.date <= point.date else { continue }
            if latest[item.folder] == nil { latest[item.folder] = item }
            if (base[item.folder]?.date ?? .distantFuture) > since { base[item.folder] = item }
        }
        var increases = [Growth.Increase]()
        var reductions: Int64 = 0
        for folder in tracking {
            guard let start = base[folder], let end = latest[folder], end.date > since, start.date < end.date,
                  end.date >= point.date.addingTimeInterval(-6 * 3600),
                  start.sameFolder(as: end) else { continue }
            if end.bytes <= start.bytes {
                reductions += min(Int64.max - reductions, start.bytes - end.bytes)
                continue
            }
            increases.append(.init(folder: folder, from: start.date, to: end.date, bytes: end.bytes - start.bytes))
        }
        increases.sort { $0.bytes > $1.bytes }
        let recurring = patterns(to: point, threshold: threshold, tracking: tracking)
        guard drop >= threshold || increases.first.map({ $0.bytes >= threshold }) == true || !recurring.isEmpty else { return nil }
        return Growth(recurring: recurring, lastHour: lastHour >= threshold ? lastHour : 0, since: since,
                      drop: drop >= threshold ? drop : 0, increases: increases, reductions: reductions)
    }

    public struct Forecast: Sendable {
        public let days: Int
        public let bytesPerDay: Double
        public let daysToTarget: Double
        public let daysToFull: Double
    }

    /// Use the median of successive daily losses so a single large download cannot drive a forecast.
    public func forecast(at current: Point, target: Int64) -> Forecast? {
        guard target >= 0, target < current.total, current.free > 0 else { return nil }
        var recent = current
        var losses = [Double]()
        for day in 1...7 {
            let end = current.date.addingTimeInterval(-86_400 * Double(day))
            guard let prior = points.last(where: { $0.date <= end }), prior.total == current.total,
                  end.timeIntervalSince(prior.date) <= 6 * 3600 else { break }
            losses.append(Double(prior.free - recent.free) * 86_400 / recent.date.timeIntervalSince(prior.date))
            recent = prior
        }
        guard losses.count >= 3, losses.filter({ $0 > 0 }).count * 3 >= losses.count * 2,
              recent.free > current.free else { return nil }
        losses.sort()
        let rate = (losses[(losses.count - 1) / 2] + losses[losses.count / 2]) / 2
        return Forecast(days: losses.count, bytesPerDay: rate, daysToTarget: Double(max(0, current.free - target)) / rate,
                        daysToFull: Double(current.free) / rate)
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

    mutating func record(_ point: Point?, watching: Set<TrackedFolder>, measured: [Measurement], now: Date,
                         includeResources: Bool = false, preserving boundaries: [Date] = []) -> Bool {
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
                          !boundaries.contains(where: { abs(last.date.timeIntervalSince($0)) <= 20 }),
                          measurements.contains(where: { $0.folder == item.folder && $0.date < last.date &&
                              (item.resources == nil || last.resources == nil || $0.resources != nil) }) {
                    // Keep the first reading so an immediate second measurement can show growth.
                    measurements.remove(at: index)
                }
            }
            measurements.append(item)
            changed = true
        }
        if !measured.isEmpty {
            measurements.sort { $0.date < $1.date }
            // Extra readings at incident boundaries share the original archive budget.
            let excess = measurements.count - 2162 * (TrackedFolder.presets.count + TrackedFolder.customLimit)
            if excess > 0 { measurements.removeFirst(excess) }
        }
        // Bound detail independently of the 90-day folder totals and the support file size.
        let since = now.addingTimeInterval(-7 * 86_400)
        var rows = [TrackedFolder: Int]()
        var snapshots = [TrackedFolder: Int]()
        for index in measurements.indices.reversed() {
            let reading = measurements[index]
            guard let detail = reading.resources else { continue }
            let folder = reading.folder
            rows[folder, default: 0] += detail.entries.count
            snapshots[folder, default: 0] += 1
            if !includeResources || reading.date < since || rows[folder, default: 0] > 2048 ||
                snapshots[folder, default: 0] > 32 {
                measurements[index].resources = nil
                changed = true
            }
        }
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
                       measured: [StorageTrend.Measurement] = [], now: Date = .now, includeResources: Bool = false,
                       rapidCheck: StorageTrend.RapidCheck? = nil, clearRapidChecks: Bool = false,
                       preserving boundaries: [Date] = []) throws -> StorageTrend {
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
        let changed = next.record(point, watching: watching, measured: measured, now: now,
                                  includeResources: includeResources, preserving: boundaries)
        if next.updateRapidChecks(rapidCheck, clear: clearRapidChecks, now: now) || changed {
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
