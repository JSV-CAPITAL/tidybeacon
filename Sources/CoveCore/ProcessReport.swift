import AppKit
import Darwin
import Foundation

public struct ProcessLoad: Identifiable, Sendable {
    public var id: pid_t { main.pid }
    public let main: AppUsage
    public let name: String
    public let helperCount: Int
    public let residentBytes: Int64?
    public let cpu: Double?
    let busySince: Date?
    public let sustained: Bool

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
        let old = previous.flatMap { (0...10).contains(date.timeIntervalSince($0.date)) ? $0 : nil }
        let busy = Dictionary(uniqueKeysWithValues: (old?.apps ?? []).map { ($0.id, $0) })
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
            // Newly launched helpers have no interval yet. Never attribute previous PID owners' CPU.
            let cpu = main.cpu(since: old?.samples[pid]).map { base in
                members.reduce(base) { $1.pid == pid ? $0 : $0 + ($1.cpu(since: old?.samples[$1.pid]) ?? 0) }
            }
            let start: Date? = apps[pid] != nil && (cpu ?? 0) >= 0.8 ? busy[pid]?.busySince ?? date : nil
            let load = ProcessLoad(main: main, name: name, helperCount: members.count - 1,
                                   residentBytes: CleanupOutcome.total(members.lazy.map { Optional($0.residentBytes) }),
                                   cpu: cpu, busySince: start, sustained: start.map { date.timeIntervalSince($0) >= 60 } ?? false)
            if apps[pid] != nil { foreground.append(load) }
            else { others.append(load) }
        }
        self.apps = foreground
        background = others
    }
}
