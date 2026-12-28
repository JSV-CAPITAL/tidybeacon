import Foundation

/// Time-aligned snapshots of system load. Only numeric aggregates and fixed enums
/// cross the persistence boundary. Simultaneous signals have independent lifetimes.
public struct PerformanceTimeline: Sendable {
    public enum Heat: String, Codable, Sendable {
        case nominal = "Nominal", fair = "Fair", serious = "Serious", critical = "Critical", unknown = "Unknown"

        init(_ state: ProcessInfo.ThermalState) {
            switch state {
            case .nominal: self = .nominal
            case .fair: self = .fair
            case .serious: self = .serious
            case .critical: self = .critical
            @unknown default: self = .unknown
            }
        }
    }

    public enum Signal: String, Codable, CaseIterable, Sendable {
        case cpu = "Sustained CPU load"
        case pressure = "Memory pressure"
        case thermal = "High thermal load"
        case workers = "Background group activity"
    }

    public struct Sample: Codable, Sendable {
        public let date: Date
        public let cpu: Double?
        public let pressure: CarePerformance.Pressure
        public let thermal: Heat
        public let swap: Int64?
        public let free: Int64?
        public let workers: Int?
        public let workersPartial: Bool
        public let writesPerSecond: Int64?
        public let writesPartial: Bool
        let busyWorkers: Bool?

        // A nil result breaks the episode. Missing data never proves recovery.
        func elevated(_ signal: Signal, active: Bool) -> Bool? {
            switch signal {
            case .cpu: cpu.map { active ? $0 > 0.80 : $0 >= 0.90 }
            case .pressure: pressure == .unknown ? nil : pressure.elevated
            case .thermal: thermal == .unknown ? nil : thermal == .serious || thermal == .critical
            case .workers: busyWorkers
            }
        }

        func level(_ signal: Signal) -> Double {
            switch signal {
            case .cpu: cpu ?? 0
            case .pressure: pressure == .critical ? 2 : 1
            case .thermal: thermal == .critical ? 2 : 1
            case .workers: Double(workers ?? 0)
            }
        }

        var valid: Bool {
            (cpu.map { (0...1).contains($0) } ?? true) &&
            (swap ?? 0) >= 0 && (free ?? 0) >= 0 && (workers ?? 0) >= 0 && (writesPerSecond ?? 0) >= 0
        }
    }

    public struct Episode: Identifiable, Codable, Sendable {
        public enum Status: String, Codable, Sendable {
            case active = "Active", recovered = "Recovered", interrupted = "Recovery unknown"
        }

        public let id: UUID
        public let signal: Signal
        public let onset: Sample
        public fileprivate(set) var peak: Sample
        public fileprivate(set) var last: Sample
        public fileprivate(set) var status: Status = .active

        init(_ signal: Signal, _ sample: Sample) {
            id = UUID()
            self.signal = signal
            onset = sample
            peak = sample
            last = sample
        }

        mutating func update(_ sample: Sample) {
            if sample.level(signal) > peak.level(signal) { peak = sample }
            last = sample
        }

        var valid: Bool {
            onset.date <= peak.date && peak.date <= last.date && onset.valid && peak.valid && last.valid &&
            onset.elevated(signal, active: false) == true && peak.elevated(signal, active: true) == true
        }
    }

    private struct Archive: Codable {
        let episodes: [Episode]
        let lastGap: Date?
    }

    private static let capacity = 128
    private static let retention: TimeInterval = 7 * 24 * 3600
    public private(set) var enabled = false
    public private(set) var unreadable = false
    public private(set) var episodes = [Episode]()
    public private(set) var lastGap: Date?
    private var started: Date
    private var previous: Date?
    private var candidate: Episode?
    private var checkpoint: Date

    public init(saved: Data? = nil, now: Date = .now) {
        started = now
        checkpoint = now
        guard let saved else { return }
        guard saved.count <= 1_048_576,
              let archive = try? JSONDecoder().decode(Archive.self, from: saved),
              archive.episodes.count <= Self.capacity,
              Set(archive.episodes.map(\.id)).count == archive.episodes.count,
              archive.episodes.allSatisfy(\.valid) else {
            unreadable = true
            return
        }
        enabled = true
        episodes = archive.episodes
        lastGap = archive.lastGap
        expire(at: now)
        // A process restart cannot establish continuity with a previous sample.
        if episodes.contains(where: { $0.status == .active }) { interrupt(at: now) }
    }

    public mutating func reset(enabled: Bool, now: Date = .now) {
        self = Self(now: now)
        self.enabled = enabled
    }

    public func encoded() throws -> Data? {
        guard enabled else { return nil }
        return try JSONEncoder().encode(Archive(episodes: episodes, lastGap: lastGap))
    }

    private mutating func expire(at now: Date) {
        let cutoff = now - Self.retention
        episodes.removeAll { $0.onset.date <= cutoff || $0.last.date > now }
        if let lastGap, lastGap <= cutoff || lastGap > now { self.lastGap = nil }
    }

    private mutating func interrupt(at date: Date) {
        lastGap = date
        candidate = nil
        started = date
        for i in episodes.indices where episodes[i].status == .active {
            episodes[i].status = .interrupted
        }
    }

    /// Returns true on transitions, expiry or a periodic checkpoint. The caller
    /// can persist that snapshot without rewriting the archive on every sample.
    @discardableResult
    public mutating func observe(at now: Date, cpu: Double?, pressure: CarePerformance.Pressure,
                                 thermal: ProcessInfo.ThermalState, swap: Int64?, free: Int64?,
                                 diskDate: Date, report: ProcessReport?) -> Bool {
        guard enabled, previous != now else { return false }
        let count = episodes.count
        let gap = lastGap
        expire(at: now)
        if let previous, !(0...ProcessReport.maximumGap).contains(now.timeIntervalSince(previous)) {
            interrupt(at: now)
        }
        previous = now
        let fresh = report.flatMap { value in
            value.date >= started && (0...ProcessReport.maximumGap).contains(now.timeIntervalSince(value.date)) ? value : nil
        }
        let diskFresh = diskDate >= started && (0...25).contains(now.timeIntervalSince(diskDate))
        let workers = fresh.map { $0.workers.reduce(0) { $0 + $1.members.count } }
        let partial = fresh?.workersIncomplete == true
        let busy = fresh?.workers.contains(where: \.needsReview)
        // Workers are already included as background processes.
        let writes = fresh.flatMap { value in
            let rates = (value.apps + value.background).compactMap(\.writesPerSecond)
            let total = CleanupOutcome.total(rates.lazy.map { Optional($0) })
            return value.writesIncomplete && total == 0 ? nil : total
        }
        let sample = Sample(date: now, cpu: cpu.flatMap { (0...1).contains($0) ? $0 : nil },
                            pressure: pressure, thermal: Heat(thermal),
                            swap: swap.flatMap { $0 >= 0 ? $0 : nil },
                            free: free.flatMap { diskFresh && $0 >= 0 ? $0 : nil },
                            workers: partial && workers == 0 ? nil : workers, workersPartial: partial,
                            writesPerSecond: writes, writesPartial: fresh?.writesIncomplete == true,
                            busyWorkers: partial && busy == false ? nil : busy)
        var changed = count != episodes.count || gap != lastGap
        for signal in Signal.allCases {
            if advance(signal, sample) { changed = true }
        }
        guard changed || now.timeIntervalSince(checkpoint) >= 60 && episodes.contains(where: { $0.status == .active })
        else { return false }
        checkpoint = now
        return true
    }

    private mutating func advance(_ signal: Signal, _ sample: Sample) -> Bool {
        if let i = episodes.firstIndex(where: { $0.status == .active && $0.signal == signal }) {
            guard let elevated = sample.elevated(signal, active: true) else {
                episodes[i].status = .interrupted
                lastGap = sample.date
                return true
            }
            if elevated {
                episodes[i].update(sample)
            } else {
                episodes[i].last = sample
                episodes[i].status = .recovered
            }
            return !elevated
        }
        guard sample.elevated(signal, active: false) == true else {
            if signal == .cpu { candidate = nil }
            return false
        }
        var event = Episode(signal, sample)
        if signal == .cpu {
            if var pending = candidate {
                pending.update(sample)
                event = pending
            }
            guard sample.date.timeIntervalSince(event.onset.date) >= 60 else {
                candidate = event
                return false
            }
            candidate = nil
        }
        episodes.insert(event, at: 0)
        if episodes.count > Self.capacity, let index = episodes.lastIndex(where: { $0.status != .active }) {
            episodes.remove(at: index)
        }
        return true
    }
}
