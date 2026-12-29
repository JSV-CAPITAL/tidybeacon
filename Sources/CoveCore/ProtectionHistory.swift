import Foundation

public extension MalwareReport {
    func newFindings(comparedTo prior: [MalwareFinding]) -> [MalwareFinding] {
        guard !findings.isEmpty, !prior.isEmpty else { return findings }
        let known = Dictionary(prior.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return findings.filter { item in
            guard let previous = known[item.id] else { return true }
            return previous.stamp != item.stamp || previous.threat != item.threat
        }
    }
}

/// Local summaries only. Names, selected paths and engine output stay out of preferences.
public struct ProtectionHistory: Codable, Sendable {
    public enum Action: String, Codable, Sendable {
        case quick = "Quick Scan", full = "Full Home Scan", custom = "Custom Scan"
        case downloads = "New downloads", applications = "New or updated apps", watched = "Watched folder"
        case refresh = "Signature update", selfTest = "Scanner self-test", quarantine = "Quarantine", restore = "Restore"

        public init(_ scope: MalwareScope) {
            switch scope {
            case .quick: self = .quick
            case .full: self = .full
            case .custom: self = .custom
            case .downloads: self = .downloads
            case .watched: self = .watched
            case .applications: self = .applications
            }
        }
    }

    public struct Event: Identifiable, Codable, Sendable {
        public let id: UUID
        public let date: Date
        public let action: Action
        public let failed: Bool
        public let partial: Bool
        public let checked: Int?
        public let skipped: Int
        public let flagged: Int

        public var summary: String {
            if failed { return "Failed" }
            guard let checked else { return "Completed" }
            return "\(checked.formatted()) checked · \(flagged) flagged · \(skipped.formatted()) skipped" +
                (partial ? " · Partial" : "")
        }
    }

    public private(set) var events: [Event] = []
    public init() {}

    public mutating func record(_ action: Action, failed: Bool = false, at date: Date = .now) {
        append(Event(id: UUID(), date: date, action: action, failed: failed, partial: false,
                     checked: nil, skipped: 0, flagged: 0))
    }

    public mutating func record(_ report: MalwareReport) {
        append(Event(id: UUID(), date: report.date, action: Action(report.scope), failed: false, partial: report.partial,
                     checked: report.checked, skipped: report.skipped, flagged: report.findings.count))
    }

    private mutating func append(_ event: Event) {
        events.insert(event, at: 0)
        if events.count > 60 { events.removeLast(events.count - 60) }
    }
}

public struct SignatureRefresh: Codable, Sendable {
    public private(set) var lastSuccess: Date?
    public private(set) var retryAfter: Date?
    private var failures = 0
    private var attempted: Date?
    public init() {}

    // Old app schedules stored only the deadline and the retry count.
    private static let hours = [1, 2, 4, 8, 12]
    public var lastAttempt: Date? {
        if let attempted { return attempted }
        if let retryAfter, (1...Self.hours.count).contains(failures) {
            return retryAfter - Double(Self.hours[failures - 1] * 3600)
        }
        return lastSuccess
    }

    public mutating func merge(_ other: Self?) {
        guard let other, let attempt = other.lastAttempt, attempt > (lastAttempt ?? .distantPast) else { return }
        self = other
    }

    public mutating func finished(success: Bool, at now: Date = .now) {
        attempted = now
        if success {
            lastSuccess = now
            retryAfter = nil
            failures = 0
        } else {
            // Avoid repeatedly contacting the mirror during an outage or cooldown.
            let hours = Self.hours
            failures = min(max(failures, 0), hours.count - 1) + 1
            retryAfter = now + Double(hours[failures - 1] * 3600)
        }
    }

    public func next(ready: Bool, now: Date = .now) -> Date {
        if let retryAfter { return retryAfter }
        guard ready, let lastSuccess else { return now }
        return lastSuccess + 12 * 3600
    }
}
