import AppKit
import Darwin
import Foundation

/// Compare whole-Mac readings only after the requested app instance actually terminates.
public struct QuitObservation: Sendable {
    public enum State: Equatable, Sendable { case waiting, sampling, ready, unavailable }
    private let request: Date
    private var last: Date
    private var exit: Date?

    public init?(requested: Date, baseline: Date) {
        guard (0...6).contains(requested.timeIntervalSince(baseline)) else { return nil }
        request = requested
        last = baseline
    }

    public mutating func observe(at date: Date, terminated: Bool) -> State {
        guard date >= last, date.timeIntervalSince(last) <= 6,
              date.timeIntervalSince(request) <= 60 else { return .unavailable }
        last = date
        guard terminated else { return .waiting }
        if exit == nil { exit = date }
        // Skip the CPU interval that includes the quit itself.
        return date.timeIntervalSince(exit ?? date) >= 6 ? .ready : .sampling
    }
}

public struct ProcessLoad: Identifiable, Sendable {
    public struct Reading: Sendable {
        public let date: Date
        public let cpu: Double?
        public let residentBytes: Int64?
        public let writtenBytes: Int64?
        public let writesPerSecond: Int64?
    }

    public struct Helper: Identifiable, Sendable {
        public let id: pid_t
        public let name: String
        public let cpu: Double?
        public let residentBytes: Int64
        public let writtenBytes: Int64?
        public let writesPerSecond: Int64?
    }

    public var id: pid_t { main.pid }
    public let main: AppUsage
    public let name: String
    public let helpers: [Helper]
    public var helperCount: Int { helpers.count }
    public let history: [Reading]
    public let residentBytes: Int64?
    public let cpu: Double?
    /// Bytes reported by macOS in the latest sample interval, across all volumes.
    public let writtenBytes: Int64?
    public let writesPerSecond: Int64?
    fileprivate let writeHistory: [(start: Date, end: Date, bytes: Int64)]
    let busySince: Date?
    let largeSince: Date?
    public let sustained: Bool
    public let sustainedMemory: Bool

    public func reading(_ metric: AppUsage.Metric) -> Double? {
        switch metric {
        case .memory: return residentBytes.map(Double.init)
        case .cpu: return cpu
        case .writes: return writesPerSecond.map(Double.init)
        }
    }
}

public struct ProcessReport: Sendable {
    public typealias Applications = [pid_t: (name: String, bundle: String?)]
    public static let maximumGap: TimeInterval = 10
    public let date: Date
    let interruptedAt: Date?
    public let apps: [ProcessLoad]
    public let background: [ProcessLoad]
    /// An alternate view of background processes, never additive to their totals.
    public let workers: [WorkerGroup]
    public let workersIncomplete: Bool
    public let incomplete: Bool
    /// Some processes or helpers lack consecutive counters for the latest interval.
    public let writesIncomplete: Bool
    let samples: [pid_t: AppUsage]

    /// Positive observed writes from complete intervals within the requested window.
    /// Only live instances retain samples, for at most ten minutes. Writes are not net growth.
    public func recentWriters(since: Date, until: Date = .distantFuture) -> [(load: ProcessLoad, bytes: Int64)] {
        (apps + background).compactMap { load -> (load: ProcessLoad, bytes: Int64)? in
            let window = load.writeHistory.lazy.filter { $0.start >= since && $0.end <= until }
            guard let bytes = CleanupOutcome.total(window.map { Optional($0.bytes) }) else { return nil }
            return (load, bytes)
        }.sorted { $0.bytes == $1.bytes ? $0.load.id < $1.load.id : $0.bytes > $1.bytes }
    }

    @MainActor public static func visibleApps(excluding excluded: pid_t? = nil) -> Applications {
        var apps = Applications()
        for app in NSWorkspace.shared.runningApplications where app.activationPolicy == .regular &&
            !app.isTerminated && app.processIdentifier > 1 && app.processIdentifier != excluded {
            apps[app.processIdentifier] = (app.localizedName ?? "App \(app.processIdentifier)", app.bundleURL?.path)
        }
        return apps
    }

    public static func read(apps: Applications, previous: Self?) -> Self {
        let size = proc_listpids(UInt32(PROC_UID_ONLY), getuid(), nil, 0)
        let stride = MemoryLayout<pid_t>.stride
        var buffer = [pid_t](repeating: 0, count: min(100_000, max(0, Int(size)) / stride + 64))
        let capacity = Int32(buffer.count * stride)
        let count = proc_listpids(UInt32(PROC_UID_ONLY), getuid(), &buffer, capacity)
        let pids = Set(buffer.prefix(max(0, Int(count)) / stride)).union(apps.keys)
        var samples = [pid_t: AppUsage]()
        for pid in pids { samples[pid] = AppUsage.read(pid: pid, includeWrites: true) }
        return Self(apps: apps, samples: samples, previous: previous, date: .now,
                    incomplete: count <= 0 || count >= capacity || samples.count != pids.count) { pid in
            guard let sample = samples[pid], let binary = path(pid),
                  let live = AppUsage.read(pid: pid), live.sameProcess(as: sample),
                  live.parent == sample.parent, live.name == sample.name else { return nil }
            return binary
        }
    }

    static func path(_ pid: pid_t) -> String? {
        var bytes = [UInt8](repeating: 0, count: 4 * Int(MAXPATHLEN))
        let length = UInt32(bytes.count)
        guard proc_pidpath(pid, &bytes, length) > 0 else { return nil }
        return String(bytes: bytes.prefix { $0 != 0 }, encoding: .utf8)
    }

    init(apps: Applications, samples: [pid_t: AppUsage], previous: Self?, date: Date,
         incomplete: Bool = false, executable: (pid_t) -> String?) {
        self.samples = samples
        self.date = date
        self.incomplete = incomplete
        let old = previous.flatMap { date > $0.date && date.timeIntervalSince($0.date) <= Self.maximumGap ? $0 : nil }
        interruptedAt = previous != nil && old == nil ? date : old?.interruptedAt
        let loads = Dictionary(uniqueKeysWithValues: ((old?.apps ?? []) + (old?.background ?? [])).map { ($0.id, $0) })
        var missedWrites = incomplete || old?.incomplete != false || old?.samples.count != samples.count
        func rate(_ bytes: Int64?) -> Int64? {
            guard let bytes, let old else { return nil }
            return Int64(exactly: (Double(bytes) / date.timeIntervalSince(old.date)).rounded())
        }
        var binaries = [pid_t: String]()
        var unknown = Set<pid_t>()
        func binary(_ pid: pid_t) -> String? {
            if let known = binaries[pid] { return known }
            guard !unknown.contains(pid), let path = executable(pid), path.hasPrefix("/"),
                  !path.hasSuffix("/"), !path.contains("/../"), !path.contains("/./"),
                  path.rangeOfCharacter(from: .controlCharacters) == nil else {
                unknown.insert(pid)
                return nil
            }
            binaries[pid] = path
            return path
        }
        // A parent relationship alone can include a shell, build or unrelated child.
        func owner(_ sample: AppUsage) -> pid_t {
            var current = sample
            while apps[current.pid] == nil, let parent = samples[current.parent],
                  (parent.startSeconds, parent.startMicros) < (current.startSeconds, current.startMicros) {
                current = parent
            }
            guard current.pid != sample.pid, let path = apps[current.pid]?.bundle, path.hasSuffix(".app"),
                  binary(sample.pid)?.hasPrefix(path + "/Contents/") == true else { return sample.pid }
            return current.pid
        }
        var foreground = [ProcessLoad]()
        var others = [ProcessLoad]()
        for (pid, members) in Dictionary(grouping: samples.values, by: owner) {
            guard let main = samples[pid] else { continue }
            let name = apps[pid]?.name ?? (main.name.isEmpty ? "Process \(pid)" : main.name)
            let last = loads[pid].flatMap { main.sameProcess(as: $0.main) && name == $0.name ? $0 : nil }
            // Attribute writes only if the same live helper belonged to this app at both endpoints.
            let priorHelpers = Set(last?.helpers.map(\.id) ?? [])
            let helpers = members.compactMap { member -> ProcessLoad.Helper? in
                guard member.pid != pid else { return nil }
                let bytes = priorHelpers.contains(member.pid) ? member.writtenBytes(since: old?.samples[member.pid]) : nil
                return .init(id: member.pid, name: member.name, cpu: member.cpu(since: old?.samples[member.pid]),
                             residentBytes: member.residentBytes, writtenBytes: bytes, writesPerSecond: rate(bytes))
            }
            let cpu = main.cpu(since: last?.main).map { base in helpers.reduce(base) { $0 + ($1.cpu ?? 0) } }
            let memory = CleanupOutcome.total(members.lazy.map { Optional($0.residentBytes) })
            let counters = [main.writtenBytes(since: last?.main)] + helpers.map(\.writtenBytes)
            let partial = counters.contains(nil) || priorHelpers.count != helpers.count
            let observed = CleanupOutcome.total(counters.lazy.filter { $0 != nil })
            // Keep known positive writes even if another counter was unavailable. Never infer zero.
            let writes = partial && observed == 0 ? nil : observed
            if partial || writes == nil { missedWrites = true }
            var writesHistory = last?.writeHistory ?? []
            if let first = writesHistory.first, date.timeIntervalSince(first.start) > 600 {
                writesHistory.removeAll { date.timeIntervalSince($0.start) > 600 }
            }
            if let old, let writes, writes > 0 {
                if writesHistory.count == 200 { writesHistory.removeFirst() }
                writesHistory.append((old.date, date, writes))
            }
            let busy = (cpu ?? 0) >= 0.8 ? last?.busySince ?? date : nil
            let large = (memory ?? 0) >= 1_073_741_824 ? last?.largeSince ?? date : nil
            var history = [ProcessLoad.Reading]()
            if apps[pid] != nil {
                // Only live app instances retain a timeline. Bound both its duration and refresh count.
                history = Array((last?.history ?? []).suffix(199).drop { date.timeIntervalSince($0.date) > 600 })
                history.append(.init(date: date, cpu: cpu, residentBytes: memory,
                                     writtenBytes: writes, writesPerSecond: rate(writes)))
            }
            let load = ProcessLoad(main: main, name: name, helpers: helpers, history: history,
                                   residentBytes: memory, cpu: cpu, writtenBytes: writes, writesPerSecond: rate(writes),
                                   writeHistory: writesHistory, busySince: busy, largeSince: large,
                                   sustained: busy.map { date.timeIntervalSince($0) >= 60 } ?? false,
                                   sustainedMemory: large.map { date.timeIntervalSince($0) >= 60 } ?? false)
            if apps[pid] != nil { foreground.append(load) }
            else { others.append(load) }
        }
        self.apps = foreground
        background = others
        let grouped = WorkerGroup.collect(others, samples: samples, previous: old, date: date, path: binary)
        workers = grouped.groups
        workersIncomplete = incomplete || grouped.incomplete || grouped.groups.contains(where: \.partial)
        writesIncomplete = missedWrites
    }
}
