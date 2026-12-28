import Foundation

/// Read-only sibling processes outside an app's matched helpers. Paths are used only
/// in memory to distinguish binaries. Neither arguments nor environments are read.
public struct WorkerGroup: Identifiable, Sendable {
    public struct Member: Identifiable, Sendable {
        public let id: String
        public let pid: pid_t
        public let cpu: Double?
        public let residentBytes: Int64
        public let writesPerSecond: Int64?
    }

    private struct Key: Hashable, Sendable {
        let parent: String
        let parentPath: String
        let executable: String
    }

    private let key: Key
    var parentInstance: String { key.parent }
    public let id: UUID
    public let name: String
    public let parentName: String
    public let parentPID: pid_t
    public let members: [Member]
    public let reading: ProcessLoad.Reading
    public let partial: Bool
    public let since: Date
    private let history: [(reading: ProcessLoad.Reading, count: Int)]
    private let busySince: Date?
    private let largeSince: Date?
    private let numerousSince: Date?
    public let writes: CareApp.WriteActivity?
    public let minimumCount: Int

    public var sustainedCPU: Bool { busySince.map { reading.date.timeIntervalSince($0) >= 60 } ?? false }
    public var sustainedMemory: Bool { largeSince.map { reading.date.timeIntervalSince($0) >= 60 } ?? false }
    public var sustainedCount: Bool { numerousSince.map { reading.date.timeIntervalSince($0) >= 60 } ?? false }
    public var rapidGrowth: Bool { members.count >= 8 && members.count >= 2 * minimumCount }
    public var needsReview: Bool {
        sustainedCPU || sustainedMemory || sustainedCount || rapidGrowth || writes?.repeated == true
    }

    static func collect(_ rows: [ProcessLoad], samples: [pid_t: AppUsage], previous: ProcessReport?,
                        date: Date, path: (pid_t) -> String?) -> (groups: [Self], incomplete: Bool) {
        let prior = Dictionary(uniqueKeysWithValues: (previous?.workers ?? []).map { ($0.key, $0) })
        var groups = [Self]()
        var missing = false
        for (pid, children) in Dictionary(grouping: rows, by: { $0.main.parent }) where children.count > 1 && pid > 1 {
            guard let parent = samples[pid], let parentPath = path(pid) else {
                missing = true
                continue
            }
            var siblings = [String: [ProcessLoad]]()
            for child in children {
                guard (parent.startSeconds, parent.startMicros) < (child.main.startSeconds, child.main.startMicros),
                      let binary = path(child.id) else {
                    missing = true
                    continue
                }
                siblings[binary, default: []].append(child)
            }
            for (binary, matches) in siblings where matches.count > 1 {
                let key = Key(parent: parent.instance, parentPath: parentPath, executable: binary)
                let old = prior[key]
                let instances = Set(old?.members.map(\.id) ?? [])
                let shared = matches.filter { instances.contains($0.main.instance) }
                groups.append(Self(key: key, parent: pid, rows: matches, shared: shared,
                                   old: shared.isEmpty ? nil : old, previous: previous?.date, date: date))
            }
        }
        groups.sort {
            if $0.needsReview != $1.needsReview { return $0.needsReview }
            if $0.members.count != $1.members.count { return $0.members.count > $1.members.count }
            return ($0.members.first?.pid ?? 0) < ($1.members.first?.pid ?? 0)
        }
        return (groups, missing)
    }

    private init(key: Key, parent: pid_t, rows: [ProcessLoad], shared: [ProcessLoad],
                 old: Self?, previous: Date?, date: Date) {
        self.key = key
        id = old?.id ?? UUID()
        since = old?.since ?? date
        name = (key.executable as NSString).lastPathComponent
        parentName = (key.parentPath as NSString).lastPathComponent
        parentPID = parent
        // A process must belong to this same group at both ends of an interval.
        let common = Set(shared.map(\.id))
        members = rows.map {
            Member(id: $0.main.instance, pid: $0.id, cpu: common.contains($0.id) ? $0.cpu : nil,
                   residentBytes: $0.main.residentBytes,
                   writesPerSecond: common.contains($0.id) ? $0.writesPerSecond : nil)
        }.sorted { $0.pid < $1.pid }
        let churn = shared.count != rows.count || shared.count != old?.members.count
        let cpus = shared.compactMap(\.cpu)
        let cpuSum = cpus.reduce(0, +)
        let cpu = (churn || cpus.count < rows.count) && cpuSum == 0 ? nil : cpuSum
        let memory = CleanupOutcome.total(rows.map { $0.residentBytes })
        let counters = shared.compactMap(\.writtenBytes)
        let bytes = CleanupOutcome.total(counters.map(Optional.some))
        let writes = (churn || counters.count < rows.count) && bytes == 0 ? nil : bytes
        let rate = writes.flatMap { bytes in
            previous.flatMap { Int64(exactly: (Double(bytes) / date.timeIntervalSince($0)).rounded()) }
        }
        partial = churn || cpus.count < rows.count || counters.count < rows.count || memory == nil || rate == nil
        let point = ProcessLoad.Reading(date: date, cpu: cpu, residentBytes: memory,
                                        writtenBytes: writes, writesPerSecond: rate)
        reading = point
        var window = Array((old?.history ?? []).suffix(63).drop { date.timeIntervalSince($0.reading.date) > 60 })
        window.append((point, rows.count))
        history = window
        minimumCount = window.map(\.count).min() ?? rows.count
        self.writes = CareApp.activity(window.map(\.reading), at: date)
        busySince = (cpu ?? 0) >= 0.8 ? old?.busySince ?? date : nil
        largeSince = (memory ?? 0) >= 1_073_741_824 ? old?.largeSince ?? date : nil
        numerousSince = rows.count >= 16 ? old?.numerousSince ?? date : nil
    }
}
