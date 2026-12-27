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
    }

    public struct Helper: Identifiable, Sendable {
        public let id: pid_t
        public let name: String
        public let cpu: Double?
        public let residentBytes: Int64
    }

    public var id: pid_t { main.pid }
    public let main: AppUsage
    public let name: String
    public let helpers: [Helper]
    public var helperCount: Int { helpers.count }
    public let history: [Reading]
    public let residentBytes: Int64?
    public let cpu: Double?
    let busySince: Date?
    let largeSince: Date?
    public let sustained: Bool
    public let sustainedMemory: Bool

    public func reading(_ metric: AppUsage.Metric) -> Double? {
        metric == .memory ? residentBytes.map(Double.init) : cpu
    }
}

public struct ProcessReport: Sendable {
    public typealias Applications = [pid_t: (name: String, bundle: String?)]
    public let date: Date
    public let apps: [ProcessLoad]
    public let background: [ProcessLoad]
    public let incomplete: Bool
    private let samples: [pid_t: AppUsage]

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
        for pid in pids { samples[pid] = AppUsage.read(pid: pid) }
        return Self(apps: apps, samples: samples, previous: previous, date: .now,
                    incomplete: count <= 0 || count >= capacity || samples.count != pids.count) { pid in
            var bytes = [UInt8](repeating: 0, count: 4 * Int(MAXPATHLEN))
            let length = UInt32(bytes.count)
            guard proc_pidpath(pid, &bytes, length) > 0 else { return nil }
            return String(decoding: bytes.prefix { $0 != 0 }, as: UTF8.self)
        }
    }

    init(apps: Applications, samples: [pid_t: AppUsage], previous: Self?, date: Date,
         incomplete: Bool = false, executable: (pid_t) -> String?) {
        self.samples = samples
        self.date = date
        self.incomplete = incomplete
        let old = previous.flatMap { date > $0.date && date.timeIntervalSince($0.date) <= 10 ? $0 : nil }
        let loads = Dictionary(uniqueKeysWithValues: ((old?.apps ?? []) + (old?.background ?? [])).map { ($0.id, $0) })
        // A parent relationship alone can include a shell, build or unrelated child.
        func owner(_ sample: AppUsage) -> pid_t {
            var current = sample
            while apps[current.pid] == nil, let parent = samples[current.parent],
                  (parent.startSeconds, parent.startMicros) < (current.startSeconds, current.startMicros) {
                current = parent
            }
            guard current.pid != sample.pid, let path = apps[current.pid]?.bundle, path.hasSuffix(".app"),
                  executable(sample.pid)?.hasPrefix(path + "/Contents/") == true else { return sample.pid }
            return current.pid
        }
        var foreground = [ProcessLoad]()
        var others = [ProcessLoad]()
        for (pid, members) in Dictionary(grouping: samples.values, by: owner) {
            guard let main = samples[pid] else { continue }
            let name = apps[pid]?.name ?? (main.name.isEmpty ? "Process \(pid)" : main.name)
            let last = loads[pid].flatMap { main.sameProcess(as: $0.main) && name == $0.name ? $0 : nil }
            // Newly launched helpers have no interval yet. Never attribute previous PID owners' CPU.
            let helpers = members.compactMap { member -> ProcessLoad.Helper? in
                guard member.pid != pid else { return nil }
                return .init(id: member.pid, name: member.name, cpu: member.cpu(since: old?.samples[member.pid]),
                             residentBytes: member.residentBytes)
            }
            let cpu = main.cpu(since: last?.main).map { base in helpers.reduce(base) { $0 + ($1.cpu ?? 0) } }
            let memory = CleanupOutcome.total(members.lazy.map { Optional($0.residentBytes) })
            let busy = (cpu ?? 0) >= 0.8 ? last?.busySince ?? date : nil
            let large = (memory ?? 0) >= 1_073_741_824 ? last?.largeSince ?? date : nil
            var history = [ProcessLoad.Reading]()
            if apps[pid] != nil {
                // Only live app instances retain a timeline. Bound both its duration and refresh count.
                history = Array((last?.history ?? []).suffix(199).drop { date.timeIntervalSince($0.date) > 600 })
                history.append(.init(date: date, cpu: cpu, residentBytes: memory))
            }
            let load = ProcessLoad(main: main, name: name, helpers: helpers, history: history,
                                   residentBytes: memory, cpu: cpu, busySince: busy, largeSince: large,
                                   sustained: busy.map { date.timeIntervalSince($0) >= 60 } ?? false,
                                   sustainedMemory: large.map { date.timeIntervalSince($0) >= 60 } ?? false)
            if apps[pid] != nil { foreground.append(load) }
            else { others.append(load) }
        }
        self.apps = foreground
        background = others
    }
}
