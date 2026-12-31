import Foundation

/// A volume identifier is required for continuity but never serialized. Folder and
/// resource details require the user's independently enabled local history.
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

        // Session samples are context only. Do not bridge sleep, missing samples or a partial interval.
        public func swapChange(_ readings: [(Date, Int64?)]) -> Int64? {
            let window = readings.filter { $0.0 >= start.date && $0.0 <= low.date }
            let margin = min(5, low.date.timeIntervalSince(start.date) / 4)
            guard window.count > 1, let first = window.first, let last = window.last,
                  first.0.timeIntervalSince(start.date) <= margin, low.date.timeIntervalSince(last.0) <= margin,
                  window.allSatisfy({ ($0.1 ?? -1) >= 0 }),
                  zip(window, window.dropFirst()).allSatisfy({ a, b in b.0 > a.0 && b.0.timeIntervalSince(a.0) <= 10 }),
                  let before = first.1, let after = last.1 else { return nil }
            return after - before
        }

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

    /// Background samples use a separate opt-in, cadence and local store. Reuse
    /// the live event for investigation without inserting it into live history.
    public struct BackgroundDrop: Identifiable, Codable, Sendable {
        public var id: Date { event.id }
        public let warningDate: Date
        public private(set) var event: Event
        private let fingerprint: Data
        private let reserveBytes: Int64
        public private(set) var reserveMinutes: Double?
        public private(set) var measuredFolders: Set<TrackedFolder>?
        fileprivate var totals: [StorageTrend.Measurement]?
        private(set) var resources: [BackgroundResources]?

        public struct ManagedChange: Identifiable, Sendable {
            public var id: String { folder.rawValue + token.base64EncodedString() }
            let token: Data
            public let folder: TrackedFolder
            public let before, low: Int64
            public let from, to: Date
            public var change: Int64 { low - before }
            public var rate: Double {
                let seconds = to.timeIntervalSince(from)
                return seconds > 0 ? Double(change) * 60 / seconds : 0
            }
        }

        public var hasManagedReadings: Bool { resources?.isEmpty == false }

        // These are a breakdown of observed allocations, never additions to folder totals.
        public var managedChanges: [ManagedChange] {
            guard let resources else { return [] }
            var rows = [ManagedChange]()
            for start in resources where start.date <= id + 20 {
                guard let low = resources.first(where: { $0.folder == start.folder && $0.root == start.root &&
                    $0.date >= event.low.date }) else { continue }
                var prior = [Data: Int64]()
                for item in start.entries { prior[item.id] = item.bytes }
                let changes = low.entries.compactMap { item -> ManagedChange? in
                    guard let bytes = prior[item.id] else { return nil }
                    return ManagedChange(token: item.id, folder: low.folder, before: bytes, low: item.bytes,
                                         from: start.date, to: low.date)
                }
                rows.append(contentsOf: changes.sorted(by: Self.ranked).prefix(BackgroundResources.limit))
            }
            return rows.sorted(by: Self.ranked)
        }

        private static func ranked(_ a: ManagedChange, _ b: ManagedChange) -> Bool {
            if a.rate != b.rate { return a.rate > b.rate }
            return a.change == b.change ? a.id < b.id : a.change > b.change
        }

        // A later low can change the ranking. Only compact the preceding interval
        // when opening another, bounding retained history independently of pool size.
        private mutating func compactResources() {
            guard var samples = resources else { return }
            let keep = Dictionary(grouping: managedChanges, by: \.folder)
            for i in samples.indices {
                let ids = (keep[samples[i].folder] ?? []).map(\.token)
                samples[i].retain(Set(ids))
            }
            resources = samples
        }

        public var managedPartial: Bool {
            guard let resources else { return false }
            return resources.contains(where: \.partial) || resources.count != Set(resources.map(\.folder)).count * 2 ||
                resources.reduce(0) { $0 + $1.entries.count } != managedChanges.count * 2
        }

        mutating func retainDetails(_ allowed: Set<TrackedFolder>) {
            resources?.removeAll { !allowed.contains($0.folder) }
            if resources?.isEmpty == true { resources = nil }
        }

        fileprivate var startIssues: [TrackedFolder: SpaceInventory.CoverageIssue]?
        fileprivate var lowIssues: [TrackedFolder: SpaceInventory.CoverageIssue]?

        mutating func captureStart(_ folders: Set<TrackedFolder>, before: [StorageTrend.Measurement],
                                   issues: [TrackedFolder: SpaceInventory.CoverageIssue]? = nil,
                                   details: [BackgroundResources]? = nil) {
            guard !folders.isEmpty else { return }
            measuredFolders = folders
            startIssues = issues?.filter { folders.contains($0.key) }
            totals = before.filter { folders.contains($0.folder) }
            resources = details?.filter { folders.contains($0.folder) }
        }

        mutating func captureLow(_ readings: [StorageTrend.Measurement],
                                 issues: [TrackedFolder: SpaceInventory.CoverageIssue]? = nil,
                                 details: [BackgroundResources] = []) {
            guard let measuredFolders else { return }
            lowIssues = issues?.filter { measuredFolders.contains($0.key) }
            let cutoff = id + 20
            resources?.removeAll { $0.date > cutoff }
            let eligible = details.filter { measuredFolders.contains($0.folder) }
            if !eligible.isEmpty { resources = (resources ?? []) + eligible }
            if resources?.isEmpty == true { resources = nil }
            totals?.removeAll { $0.date > cutoff }
            totals?.append(contentsOf: readings.filter { measuredFolders.contains($0.folder) })
        }

        mutating func retainFolders(_ allowed: Set<TrackedFolder>) {
            retainDetails(allowed)
            measuredFolders?.formIntersection(allowed)
            totals?.removeAll { !allowed.contains($0.folder) }
            startIssues = startIssues?.filter { allowed.contains($0.key) }
            lowIssues = lowIssues?.filter { allowed.contains($0.key) }
            if measuredFolders?.isEmpty == true {
                measuredFolders = nil
                totals = nil
                startIssues = nil
                lowIssues = nil
            }
        }

        func validEvidence(for inbox: AlertInbox?) -> Bool {
            guard let measuredFolders else { return totals == nil && startIssues == nil && lowIssues == nil && resources == nil }
            guard let inbox, let totals, !measuredFolders.isEmpty, measuredFolders.isSubset(of: inbox.measuredFolders),
                  totals.allSatisfy({ measuredFolders.contains($0.folder) }) else { return false }
            if let resources {
                let begin = resources.filter { $0.date <= id + 20 }
                let end = resources.filter { $0.date > id + 20 }
                guard !resources.isEmpty, resources.allSatisfy({ measuredFolders.contains($0.folder) }),
                      inbox.acceptsDetails(begin, at: id), inbox.acceptsDetails(end, at: event.low.date) else { return false }
            }
            let starts = totals.filter { $0.date <= id + 20 }
            let lows = totals.filter { $0.date > id + 20 }
            return startIssues?.keys.allSatisfy(measuredFolders.subtracting(starts.map(\.folder)).contains) != false &&
                lowIssues?.keys.allSatisfy(measuredFolders.subtracting(lows.map(\.folder)).contains) != false &&
                inbox.accepts(starts, at: id) && inbox.accepts(lows, at: event.low.date)
        }

        var valid: Bool {
            event.valid && (event.rapid || reserveMinutes != nil) &&
            reserveMinutes.map { $0 > 0 && $0 <= 60 } != false && event.observedWrites == nil && fingerprint.count == 32 &&
            (600...1800).contains(warningDate.timeIntervalSince(event.start.date)) &&
            warningDate <= event.low.date && reserveBytes > 0
        }

        func retained(at now: Date) -> Bool {
            id > now - 604_800 && event.last.date <= now
        }

        /// Never apply a past shortfall to another disk, or a stale reading.
        public func matches(_ point: Point?, volume: UUID?, now: Date = .now) -> Bool {
            guard let point, let volume, point.total == event.start.total, point.date >= event.last.date,
                  (0...45).contains(now.timeIntervalSince(point.date)), retained(at: now) else { return false }
            return fingerprint == BackgroundProtection.DiskComparison.key(volume, point.total, reserveBytes)
        }

        static func interrupt(_ drops: inout [Self]) {
            if drops.first?.event.status == .active { drops[0].event.status = .interrupted }
        }

        static func record(_ drops: inout [Self], before: Point?, latest: Point?,
                           disk: BackgroundProtection.DiskComparison?, reserve: StorageReserve,
                           previousWarning: Bool) {
            guard let disk, let warning = disk.warning, let before, let latest else {
                interrupt(&drops)
                return
            }
            // A flat check ends the alert, but can still show a later recovery.
            // A new rapid warning gets its own interval and inbox link.
            if let first = drops.first, first.event.status == .active,
               first.fingerprint == disk.fingerprint, first.event.last.date == before.date,
               !warning || previousWarning {
                drops[0].event.last = latest
                if latest.free < first.event.low.free {
                    drops[0].event.low = latest
                    drops[0].captureLow([])
                }
                if latest.free >= first.event.start.free { drops[0].event.status = .recovered }
                return
            }
            interrupt(&drops)
            guard warning else { return }
            if !drops.isEmpty { drops[0].compactResources() }
            let event = Event(start: before, rapid: disk.rapid, low: latest, last: latest)
            drops.insert(Self(warningDate: latest.date, event: event, fingerprint: disk.fingerprint,
                              reserveBytes: reserve.bytes, reserveMinutes: disk.reserveMinutes), at: 0)
            if drops.count > 32 { drops.removeLast() }
        }
    }

    public private(set) var enabled = false
    public private(set) var unreadable = false
    public private(set) var events = [Event]()
    private var volume: UUID?
    private var previous: Point?
    private var peak = StorageTrend.LivePeak()
    private var started: Date?

    /// Measure on the leading edge of a fast decline, before a reserve warning is due.
    /// Keep a rolling budget even across repeated spikes or volume changes.
    public struct Sampling: Sendable {
        private var previous: Point?
        private var volume: UUID?
        private var attempts = [Date]()
        public init() {}

        public mutating func begin(_ point: Point?, volume: UUID?, ready: Bool, low: Point? = nil) -> Bool {
            defer { previous = point; self.volume = volume }
            guard let current = point, let previous, let volume, volume == self.volume,
                  previous.total == current.total, ready else { return false }
            let seconds = current.date.timeIntervalSince(previous.date)
            let loss = previous.free - current.free
            guard seconds > 0, seconds <= 45 else { return false }
            attempts.removeAll { current.date.timeIntervalSince($0) >= 900 }
            guard attempts.count < 4, current.date.timeIntervalSince(attempts.last ?? .distantPast) >= 60 else { return false }
            // Capture the endpoint even if the drop stopped just before the cooldown expired.
            let trailing = low.map { low in
                low.date > (attempts.last ?? .distantPast) && low.free == current.free &&
                    low.total == current.total && (0...20).contains(current.date.timeIntervalSince(low.date))
            } ?? false
            guard trailing || (loss >= 16_000_000 && Double(loss) * 60 >= seconds * 100_000_000) else { return false }
            attempts.append(current.date)
            return true
        }
    }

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
            public let before: Int64
            public let after: Int64
            public var change: Int64 { after - before }
            public let aligned: Bool
        }
        public struct Gap: Identifiable, Sendable {
            public let id: TrackedFolder
            public let reason: String
        }
        public let gaps: [Gap]
        public let rows: [Row]
        public let expected: Int
        public let net: Int64?
        public let unexplained: Int64?

        public init(_ event: Event, history: StorageTrend, watching: Set<TrackedFolder>,
                    excluding: Set<TrackedFolder>, home: URL, ignored: Set<TrackedFolder> = [],
                    background: BackgroundDrop? = nil) {
            // One source per investigation. Never mix a partial helper pass with unrelated live totals.
            let readings = background?.totals ?? history.measurements
            let watching = background?.measuredFolders ?? watching
            expected = watching.count
            let start = event.start.date, end = event.low.date
            // At most one disk sampling interval of skew, less for short incidents.
            let tolerance = min(20, end.timeIntervalSince(start) / 4)
            let samples = Dictionary(grouping: readings.filter {
                $0.date >= start - 21_600 && $0.date <= end + tolerance
            }, by: \.folder)
            func aligned(_ reading: StorageTrend.Measurement, with endpoint: Date) -> Bool {
                let began = reading.started ?? reading.date
                return began <= reading.date && began >= endpoint - tolerance && reading.date <= endpoint + tolerance
            }
            var gaps = [Gap]()
            let matched = watching.sorted { $0.rawValue < $1.rawValue }.compactMap { folder -> Row? in
                func gap(_ reason: String) -> Row? {
                    gaps.append(Gap(id: folder, reason: reason))
                    return nil
                }
                if ignored.contains(folder) { return gap("Excluded by the Ignore List.") }
                if excluding.contains(folder) { return gap("Unavailable or replaced. Check access and measure again.") }
                if folder.overlaps(watching.subtracting([folder]), home: home) {
                    return gap("Overlaps another tracked folder.")
                }
                if let issue = background?.lowIssues?[folder] { return gap("Low point · \(issue.reason)") }
                if let issue = background?.startIssues?[folder] { return gap("Start · \(issue.reason)") }
                guard let readings = samples[folder] else { return gap("No recent readings for this drop.") }
                func nearest(_ target: Date, where eligible: (StorageTrend.Measurement) -> Bool) -> StorageTrend.Measurement? {
                    readings.filter(eligible).min {
                        let left = aligned($0, with: target), right = aligned($1, with: target)
                        if left != right { return left }
                        return abs($0.date.timeIntervalSince(target)) < abs($1.date.timeIntervalSince(target))
                    }
                }
                guard let after = nearest(end, where: { $0.date > (background?.totals == nil ? start : start + tolerance) }) else {
                    return gap("Missing a reading near the low point.")
                }
                guard let before = nearest(start, where: { $0.date < min(after.date, end) }) else {
                    return gap("No earlier reading to compare.")
                }
                guard before.sameFolder(as: after) else { return gap("Folder identity changed between readings.") }
                let matches = aligned(before, with: start) && aligned(after, with: end)
                if !matches { gaps.append(Gap(id: folder, reason: "Measurement spans a different interval.")) }
                return Row(id: folder, from: before.date, to: after.date, before: before.bytes, after: after.bytes,
                           aligned: matches)
            }
            self.gaps = gaps
            rows = matched.sorted {
                if $0.aligned != $1.aligned { return $0.aligned }
                return $0.change == $1.change ? $0.id.rawValue < $1.id.rawValue : $0.change > $1.change
            }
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
