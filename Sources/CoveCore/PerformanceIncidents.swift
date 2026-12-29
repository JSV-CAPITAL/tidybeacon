import Foundation

public extension AppUsage {
    /// A notification or delayed response must never select a new owner of the same PID.
    var instance: String { "\(pid).\(startSeconds).\(startMicros)" }
}

/// Session-only. No app names, process samples or Accessibility results are saved to disk.
public struct PerformanceIncidents: Sendable {
    public enum Reason: String, Sendable {
        case timeout = "Two response checks timed out"
        case memory = "High memory use during memory pressure"
        case cpu = "Sustained CPU use"
    }

    public struct Incident: Identifiable, Sendable {
        public let id = UUID()
        public let instance: String
        public let name: String
        public let reason: Reason
        public let before: ProcessLoad.Reading
        public fileprivate(set) var after: ProcessLoad.Reading?
        public fileprivate(set) var ended: Date?
        public fileprivate(set) var comparison: String?
    }

    public private(set) var active: [Incident] = []
    public private(set) var recent: [Incident] = []
    private var previous: Date?

    public init() {}

    public mutating func observe(_ report: ProcessReport, pressure: Bool, timeouts: Set<String>) {
        let continuous = previous.map { (0...10).contains(report.date.timeIntervalSince($0)) } ?? false
        previous = report.date
        var pending = Dictionary(uniqueKeysWithValues: active.map { ($0.instance, $0) })
        var next = [Incident]()
        for app in report.apps {
            guard let reading = app.history.last else { continue }
            let key = app.main.instance
            let reason: Reason?
            if timeouts.contains(key) { reason = .timeout }
            else if pressure && app.sustainedMemory { reason = .memory }
            else if app.sustained { reason = .cpu }
            else { reason = nil }

            if continuous, let current = pending[key], current.name == app.name {
                if reason == current.reason {
                    next.append(current)
                    pending[key] = nil
                    continue
                }
                pending[key]?.after = reading
            }
            if let reason {
                next.append(Incident(instance: key, name: app.name, reason: reason, before: reading))
            }
        }
        // An interrupted sample or a process that vanished has no trustworthy after reading.
        for var closed in pending.values {
            closed.ended = report.date
            recent.insert(closed, at: 0)
        }
        if recent.count > 40 { recent.removeLast(recent.count - 40) }
        active = next.sorted {
            if ($0.reason == .timeout) != ($1.reason == .timeout) { return $0.reason == .timeout }
            if $0.before.date != $1.before.date { return $0.before.date > $1.before.date }
            return $0.instance < $1.instance
        }
    }

    public mutating func recordComparison(_ text: String, for id: UUID) {
        if let index = active.firstIndex(where: { $0.id == id }) { active[index].comparison = text }
        if let index = recent.firstIndex(where: { $0.id == id }) { recent[index].comparison = text }
    }

    public func incident(_ id: UUID) -> Incident? {
        active.first { $0.id == id } ?? recent.first { $0.id == id }
    }

    public func liveApp(for id: UUID, in report: ProcessReport?) -> ProcessLoad? {
        guard let incident = incident(id) else { return nil }
        return report?.apps.first { $0.main.instance == incident.instance && $0.name == incident.name }
    }

    public func alerts(in report: ProcessReport, preferences: AppAlertPreferences,
                       key: (ProcessLoad) -> String?) -> [(issue: Incident, key: String)] {
        active.compactMap { issue in
            guard let app = liveApp(for: issue.id, in: report),
                  let id = key(app), !preferences.isSilenced(id, at: report.date) else { return nil }
            return (issue, id)
        }
    }

    public mutating func clearRecent() { recent.removeAll() }
}

public struct AppAlertPreferences: Codable, Sendable {
    public private(set) var silenced: [String: Date] = [:]

    public init() {}

    public func isSilenced(_ key: String, at date: Date) -> Bool {
        guard let until = silenced[key] else { return false }
        return until > date
    }

    public mutating func set(_ key: String, until: Date?, now: Date = .now) {
        silenced = silenced.filter { $0.value > now }
        guard !key.isEmpty else { return }
        silenced[key] = until.flatMap { $0 > now ? $0 : nil }
    }
}
