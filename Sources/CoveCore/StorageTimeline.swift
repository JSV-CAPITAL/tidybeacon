import Foundation

/// A volume identifier is required for continuity but never serialized. Folder and
/// resource details come from the user's remaining, independently clearable history.
public struct StorageTimeline: Sendable {
    public typealias Point = StorageTrend.Point
    public struct Event: Identifiable, Codable, Sendable {
        public enum Status: String, Codable, Sendable {
            case active = "In progress", recovered = "Recovered", interrupted = "Recovery unknown"
        }
        public var id: Date { start.date }
        public let start: Point
        public let rapid: Bool
        public fileprivate(set) var low: Point
        public fileprivate(set) var last: Point
        public fileprivate(set) var status: Status = .active
        public fileprivate(set) var observedWrites: Int64?
        public var loss: Int64 { start.free - low.free }
        public var restored: Int64 { last.free - low.free }

        fileprivate var valid: Bool {
            start.date.timeIntervalSince1970 > 0 && start.date < low.date && low.date <= last.date &&
            [start, low, last].allSatisfy { $0.total == start.total && $0.free >= 0 && $0.free <= $0.total } &&
            start.free > low.free && last.free >= low.free && (status == .recovered) == (last.free >= start.free) &&
            (observedWrites ?? 0) >= 0
        }

        fileprivate mutating func recordLow(_ point: Point, processes: ProcessReport?) {
            low = point
            observedWrites = nil
            guard let processes, (0...ProcessReport.maximumGap).contains(point.date.timeIntervalSince(processes.date)) else { return }
            let writers = processes.recentWriters(since: max(start.date, point.date - 600), until: point.date)
            observedWrites = CleanupOutcome.total(writers.map { $0.bytes })
        }
    }

    public private(set) var enabled = false
    public private(set) var unreadable = false
    public private(set) var events = [Event]()
    private var volume: UUID?
    private var previous: Point?
    private var peak = StorageTrend.LivePeak()
    private var started: Date?

    public init(saved: Data? = nil, now: Date = .now) {
        guard let saved else { return }
        guard saved.count <= 65_536, let archive = try? JSONDecoder().decode([Event].self, from: saved),
              archive.count <= 32, archive.allSatisfy(\.valid), Set(archive.map(\.id)).count == archive.count else {
            unreadable = true
            return
        }
        enabled = true
        events = archive.filter { $0.start.date > now - 604_800 && $0.last.date <= now }
        // A restart is never evidence that space has recovered.
        for i in events.indices where events[i].status == .active { events[i].status = .interrupted }
    }

    public mutating func reset(enabled: Bool) {
        self = Self()
        self.enabled = enabled
    }

    public func encoded() throws -> Data? {
        enabled ? try JSONEncoder().encode(events) : nil
    }

    @discardableResult
    public mutating func observe(_ point: Point?, volume: UUID?, threshold: Int64,
                                 rapid: StorageTrend.Pace.Warning?, processes: ProcessReport? = nil,
                                 now: Date = .now) -> Bool {
        guard enabled else { return false }
        let count = events.count
        events.removeAll { $0.start.date <= now - 604_800 || $0.last.date > now }
        var changed = events.count != count
        let next = point.flatMap { (0...45).contains(now.timeIntervalSince($0.date)) ? $0 : nil }
        if let previous, next?.date == previous.date, volume == self.volume, next?.total == previous.total { return changed }
        if let previous, next?.total != previous.total || volume != self.volume ||
            !(0...45).contains((next?.date ?? now).timeIntervalSince(previous.date)) {
            if events.first?.status == .active {
                events[0].status = .interrupted
                changed = true
            }
            peak = .init()
            started = nil
            self.previous = nil
        }
        guard let next, let volume, threshold > 0 else { return changed }
        self.volume = volume
        previous = next
        if started == nil { started = next.date }
        let drop = peak.observe(next)
        if events.first?.status == .active {
            events[0].last = next
            if next.free < events[0].low.free { events[0].recordLow(next, processes: processes) }
            if next.free >= events[0].start.free {
                events[0].status = .recovered
                peak = .init()
                peak.observe(next)
                started = next.date
            }
            return true
        }
        let start: Point
        let isRapid: Bool
        if let rapid, rapid.volume == volume, rapid.date == next.date, rapid.since >= (started ?? next.date),
           rapid.start.total == next.total, rapid.start.free - next.free == rapid.drop {
            start = rapid.start
            isRapid = true
        } else if drop >= threshold, let high = peak.highest {
            start = high
            isRapid = false
        } else { return changed }
        var event = Event(start: start, rapid: isRapid, low: next, last: next)
        event.recordLow(next, processes: processes)
        events.insert(event, at: 0)
        if events.count > 32 { events.removeLast() }
        return true
    }

    public struct Breakdown: Sendable {
        public struct Row: Identifiable, Sendable {
            public let id: TrackedFolder
            public let from: Date
            public let to: Date
            public let change: Int64
            public let aligned: Bool
        }
        public let rows: [Row]
        public let expected: Int
        public let net: Int64?
        public let unexplained: Int64?

        public init(_ event: Event, history: StorageTrend, watching: Set<TrackedFolder>,
                    excluding: Set<TrackedFolder>, home: URL) {
            expected = watching.count
            let start = event.start.date, end = event.low.date
            // At most one disk sampling interval of skew, less for short incidents.
            let tolerance = min(20, end.timeIntervalSince(start) / 4)
            let samples = Dictionary(grouping: history.measurements.filter {
                $0.date >= start - 21_600 && $0.date <= end + tolerance
            }, by: \.folder)
            let matched = watching.subtracting(excluding).compactMap { folder -> Row? in
                guard !folder.overlaps(watching.subtracting([folder]), home: home),
                      let readings = samples[folder],
                      let before = readings.last(where: { $0.date <= start + tolerance }),
                      let after = readings.last, after.date > max(start, before.date),
                      before.sameFolder(as: after) else { return nil }
                return Row(id: folder, from: before.date, to: after.date, change: after.bytes - before.bytes,
                           aligned: before.date >= start - tolerance && after.date >= end - tolerance)
            }
            rows = matched.sorted { $0.change > $1.change }
            guard matched.count == watching.count, !matched.isEmpty, matched.allSatisfy(\.aligned),
                  let increases = CleanupOutcome.total(matched.map { max(0, $0.change) }),
                  let reductions = CleanupOutcome.total(matched.map { max(0, -$0.change) }) else {
                net = nil
                unexplained = nil
                return
            }
            net = increases - reductions
            unexplained = max(0, event.loss - max(0, increases - reductions))
        }
    }
}
