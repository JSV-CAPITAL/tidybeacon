import Foundation

public enum VersionSource: String, Codable, CaseIterable, Sendable {
    case catalog = "Public catalog", publishers = "Publishers", store = "Mac App Store"
}

/// Persist timings and aggregate counts only. A scheduled lookup never grants install permission.
public struct UpdateSchedule: Codable, Sendable {
    public struct Coverage: Codable, Sendable {
        public let matched, total, limited: Int
        public let failed: Bool
    }

    public struct Record: Codable, Sendable {
        public fileprivate(set) var next: Date
        public fileprivate(set) var checked: Date?
        public fileprivate(set) var coverage: Coverage?
        public fileprivate(set) var retrying = false
    }

    public private(set) var records: [VersionSource: Record] = [:]

    public init(cadence: Cadence, since date: Date) {
        if let next = cadence.next(after: date) { records[.catalog] = Record(next: next) }
    }

    public func due(at date: Date) -> Set<VersionSource> {
        Set(records.compactMap { $0.value.next <= date ? $0.key : nil })
    }

    public mutating func set(_ source: VersionSource, enabled: Bool, cadence: Cadence, at date: Date) {
        guard source != .catalog, let next = cadence.next(after: date) else { return }
        records[source] = enabled ? Record(next: records[.catalog]?.next ?? next) : nil
    }

    public mutating func reschedule(_ cadence: Cadence, at date: Date) {
        guard let next = cadence.next(after: date) else { records = [:]; return }
        records[.catalog, default: Record(next: next)].next = next
        for key in records.keys {
            records[key]?.next = next
            records[key]?.retrying = false
        }
    }

    public mutating func record(_ results: [VersionSource: Coverage], at date: Date, cadence: Cadence) {
        guard let next = cadence.next(after: date) else { return }
        for (key, coverage) in results {
            guard let previous = records[key] else { continue }
            // Retry transient failures once. A missing listing or quota cap never triggers a new request.
            let retry = coverage.failed && !previous.retrying
            records[key] = Record(next: retry ? date + 3600 : next, checked: date, coverage: coverage, retrying: retry)
        }
    }

    public mutating func postpone(_ sources: Set<VersionSource>, at date: Date) {
        for key in sources { records[key]?.next = date + 3600 }
    }
}
