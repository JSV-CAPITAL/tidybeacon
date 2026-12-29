import Foundation

public enum VersionSource: String, Codable, CaseIterable, Sendable {
    case catalog = "Public catalog", publishers = "Publishers", store = "Mac App Store"
}

/// Persist consent, timings, position and aggregate counts. A scheduled lookup never grants install permission.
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
        // Optional for upgrades. Only a separate opt-in allows checking beyond the first page.
        public fileprivate(set) var storeOffset: Int?
    }

    public private(set) var records: [VersionSource: Record] = [:]
    private var publisherScope: String?
    public var publisherApprovalPending: Bool { publisherScope != nil && publisherScope != AppRelease.publisherScope }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        records = try values.decode([VersionSource: Record].self, forKey: .records)
        publisherScope = try values.decodeIfPresent(String.self, forKey: .publisherScope)
        if records[.publishers] != nil && publisherScope != AppRelease.publisherScope {
            records[.publishers] = nil
            publisherScope = "publisher.review"
        }
    }

    public init(cadence: Cadence, since date: Date) {
        if let next = cadence.next(after: date) { records[.catalog] = Record(next: next) }
    }

    public func due(at date: Date) -> Set<VersionSource> {
        Set(records.compactMap { $0.value.next <= date ? $0.key : nil })
    }

    public mutating func set(_ source: VersionSource, enabled: Bool, cadence: Cadence, at date: Date) {
        guard source != .catalog, let next = cadence.next(after: date) else { return }
        if source == .publishers { publisherScope = enabled ? AppRelease.publisherScope : nil }
        records[source] = enabled ? Record(next: records[.catalog]?.next ?? next) : nil
    }

    public mutating func rotateStore(_ enabled: Bool) {
        records[.store]?.storeOffset = enabled ? 0 : nil
    }

    public mutating func reschedule(_ cadence: Cadence, at date: Date) {
        guard let next = cadence.next(after: date) else { records = [:]; publisherScope = nil; return }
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
            var updated = Record(next: retry ? date + 3600 : next, checked: date, coverage: coverage, retrying: retry)
            if key == .store, let offset = previous.storeOffset {
                let start = (0..<max(0, coverage.total)).contains(offset) ? offset : 0
                // Keep the same page for the single retry. Persistent failures cannot starve later pages.
                updated.storeOffset = retry ? start : (coverage.total - start > AppRelease.storeLimit ? start + AppRelease.storeLimit : 0)
            }
            records[key] = updated
        }
    }

    public mutating func postpone(_ sources: Set<VersionSource>, at date: Date) {
        for key in sources { records[key]?.next = date + 3600 }
    }
}
