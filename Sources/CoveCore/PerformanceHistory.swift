import Foundation

/// Optional daily summaries. Process instances, paths and individual readings never enter the archive.
public struct PerformanceHistory: Sendable {
    public enum Signal: String, CaseIterable, Codable, Sendable {
        case cpu, memory, timeout, writes, workers
    }

    public struct App: Hashable, Codable, Sendable {
        public let bundleID: String
        public let version: String

        var valid: Bool {
            bundleID.utf8.count <= 255 && bundleID.wholeMatch(of: /[A-Za-z0-9-]+(\.[A-Za-z0-9-]+)+/) != nil &&
                !version.isEmpty && version.utf8.count <= 64 && version.wholeMatch(of: /[A-Za-z0-9.() _+\-]+/) != nil
        }
    }

    fileprivate struct Day: Codable, Sendable {
        let date: Date
        let app: App
        let name: String
        var signals: Set<Signal>
    }

    public struct Summary: Identifiable, Sendable {
        public let id: String
        public let name: String
        public let versions: [String]
        fileprivate let observations: [Day]

        public func days(_ signal: Signal? = nil, version: String? = nil) -> Int {
            let matches = observations.filter { day in
                (version == nil || version == day.app.version) && (signal.map(day.signals.contains) ?? true)
            }
            return Set(matches.map(\.date)).count
        }

        public var mostFrequent: Signal {
            Signal.allCases.max { days($0) < days($1) } ?? .cpu
        }
    }

    private static let limit = 1_024
    private var days: [Day] = []
    private var started: Date
    public private(set) var enabled = false
    public private(set) var unreadable = false
    public var full: Bool { days.count >= Self.limit }
    public var isEmpty: Bool { days.isEmpty }

    public init(saved: Data? = nil, now: Date = .now) {
        started = now
        guard let saved else { return }
        guard saved.count <= 1_048_576,
              let records = try? JSONDecoder().decode([Day].self, from: saved),
              records.count <= Self.limit,
              records.allSatisfy({ $0.app.valid && Self.validName($0.name) }) else {
            unreadable = true
            return
        }
        enabled = true
        days = records
        expire(at: now)
    }

    public func archive() throws -> Data? {
        enabled ? try JSONEncoder().encode(days) : nil
    }

    public mutating func reset(enabled: Bool, now: Date = .now) {
        self = Self(now: now)
        self.enabled = enabled
    }

    @discardableResult
    public mutating func expire(at now: Date) -> Bool {
        guard !days.isEmpty else { return false }
        let before = days.count
        let calendar = Calendar.current
        let start = calendar.startOfDay(for: now)
        let cutoff = calendar.date(byAdding: .day, value: -6, to: start) ?? start
        days.removeAll { $0.date < cutoff || $0.date > now || now.timeIntervalSince($0.date) >= 7 * 86_400 }
        return days.count != before
    }

    private static func validName(_ name: String) -> Bool {
        !name.isEmpty && name.utf8.count <= 128 && !name.contains("/") &&
            name.rangeOfCharacter(from: .controlCharacters) == nil
    }

    /// Keep one version per process. A replacement at the same path can have a different version.
    public static func identify(_ load: ProcessLoad, bundle path: String?) -> App? {
        guard let path else { return nil }
        return identify(load, bundle: path, apps: Applications(), executable: ProcessReport.path(load.id))
    }

    static func identify(_ load: ProcessLoad, bundle path: String, apps: Applications, executable: String?) -> App? {
        guard path.hasSuffix(".app") else { return nil }
        let url = URL(fileURLWithPath: path)
        let roots = apps.roots + [URL(fileURLWithPath: "/System/Applications")]
        guard roots.contains(where: { path.hasPrefix($0.path + "/") }),
              url.standardizedFileURL.path == path,
              directoryInfo(url).map({ $0.st_flags & UInt32(SF_DATALESS) == 0 }) == true,
              let info = metadata(url.appending(path: "Contents/Info.plist")),
              info.st_flags & UInt32(SF_DATALESS) == 0,
              let (plist, stamp) = try? apps.readPlist(url), stamp == Stamp(info),
              stamp.time < load.main.startSeconds ||
                (stamp.time == load.main.startSeconds && stamp.nanos / 1_000 <= load.main.startMicros),
              let binary = plist["CFBundleExecutable"] as? String, !binary.contains("/"),
              executable == path + "/Contents/MacOS/" + binary,
              let id = plist["CFBundleIdentifier"] as? String,
              let version = plist["CFBundleShortVersionString"] as? String ?? plist["CFBundleVersion"] as? String
        else { return nil }
        let app = App(bundleID: id, version: version)
        return app.valid ? app : nil
    }

    /// One flag per signal, version and observed day, even across relaunches or simultaneous instances.
    public mutating func observe(_ report: ProcessReport, apps: [String: App], pressure: Bool,
                                 timeouts: [String: Date]) -> Bool {
        guard enabled else { return false }
        var changed = expire(at: report.date)
        guard report.date >= started else { return changed }
        let today = Calendar.current.startOfDay(for: report.date)
        // Only the verified direct parent can receive this daily flag. Never persist worker identities.
        let parents = Set(report.workers.filter {
            report.date.timeIntervalSince(max(started, $0.since)) >= 60 &&
                ($0.sustainedCPU || (pressure && $0.sustainedMemory) || $0.writes?.repeated == true ||
                 $0.rapidGrowth || $0.sustainedCount)
        }.map(\.parentInstance))
        for load in report.apps {
            let key = load.main.instance
            guard let app = apps[key], app.valid, Self.validName(load.name),
                  let first = load.history.first?.date else { continue }
            var signals = Set<Signal>()
            if let timeout = timeouts[key], timeout >= max(started, today),
               (0...90).contains(report.date.timeIntervalSince(timeout)) { signals.insert(.timeout) }
            // Never backfill with pre-consent samples, including after clearing history.
            if report.date.timeIntervalSince(max(first, started)) >= 60 {
                if load.sustained { signals.insert(.cpu) }
                if pressure && load.sustainedMemory { signals.insert(.memory) }
                if CareApp.review(load)?.writes?.repeated == true { signals.insert(.writes) }
                if parents.contains(key) { signals.insert(.workers) }
            } else if signals.isEmpty { continue }

            if let index = days.lastIndex(where: { $0.date == today && $0.app == app }) {
                guard !signals.isSubset(of: days[index].signals) else { continue }
                days[index].signals.formUnion(signals)
            } else {
                guard !full else { continue }
                days.append(Day(date: today, app: app, name: load.name, signals: signals))
            }
            changed = true
        }
        return changed
    }

    public var summaries: [Summary] {
        Dictionary(grouping: days, by: { $0.app.bundleID }).compactMap { id, rows -> Summary? in
            guard let last = rows.last, rows.contains(where: { !$0.signals.isEmpty }) else { return nil }
            var seen = Set<String>()
            let versions = rows.reversed().map(\.app.version).filter { seen.insert($0).inserted }
            return Summary(id: id, name: last.name, versions: versions, observations: rows)
        }.sorted {
            let left = $0.days($0.mostFrequent), right = $1.days($1.mostFrequent)
            return left == right ? $0.id < $1.id : left > right
        }
    }
}
