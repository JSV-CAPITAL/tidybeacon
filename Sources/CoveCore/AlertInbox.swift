import Foundation

/// One redacted summary per category. The original findings and their review state
/// remain in their own stores, independent of snoozing or clearing the inbox.
public struct AlertInbox: Codable, Sendable, Equatable {
    public enum Kind: String, CaseIterable, Codable, Sendable {
        case malware, storage, thermal, integrity, coverage

        public init?(_ signal: HealthSignal) {
            switch signal {
            case .storage: self = .storage
            case .thermal: self = .thermal
            default: return nil
            }
        }
    }

    public struct Entry: Identifiable, Codable, Sendable, Equatable {
        public var id: Kind { kind }
        public let kind: Kind
        public let date: Date
        public let fromHelper: Bool
        public fileprivate(set) var active = true
        public fileprivate(set) var acknowledged = false
        public fileprivate(set) var snoozedUntil: Date?
        fileprivate var sent: Date?

        public func pending(at now: Date) -> Bool {
            active && !acknowledged && now >= (snoozedUntil ?? .distantPast)
        }

        fileprivate func due(at now: Date) -> Bool {
            guard pending(at: now), date <= now else { return false }
            guard let sent else { return true }
            return sent < date && now.timeIntervalSince(sent) >= 3600
        }
    }

    public var afterQuit = false {
        didSet { if !afterQuit { deliveryFailed = false } }
    }
    public internal(set) var deliveryFailed = false
    public private(set) var entries = [Entry]()

    public init() {}

    var valid: Bool {
        entries.count <= Kind.allCases.count && entries.count == Set(entries.map(\.kind)).count
    }

    public mutating func observe(_ kind: Kind, active: Bool, helper: Bool, at now: Date) {
        let old = entries.first { $0.kind == kind }
        if let old, old.date >= now { return }
        if !active {
            if let index = entries.firstIndex(where: { $0.kind == kind }) { entries[index].active = false }
            return
        }
        // A new detection can require review even if an earlier one was acknowledged.
        if old?.active == true && kind != .malware && kind != .integrity { return }
        entries.removeAll { $0.kind == kind }
        entries.insert(Entry(kind: kind, date: now, fromHelper: helper,
                             snoozedUntil: old?.snoozedUntil, sent: old?.sent), at: 0)
    }

    mutating func observe(_ status: BackgroundProtection.Status) {
        if status.freeBytes != nil {
            observe(.storage, active: status.lowSpace, helper: true, at: status.date)
        }
        observe(.thermal, active: status.thermalWarning, helper: true, at: status.date)
        observe(.coverage, active: status.incomplete, helper: true, at: status.date)
        if status.lastFlaggedAt == status.date { observe(.malware, active: true, helper: true, at: status.date) }
        if status.lastIntegrityChange == status.date { observe(.integrity, active: true, helper: true, at: status.date) }
    }

    public mutating func acknowledge(_ entry: Entry) {
        guard let index = entries.firstIndex(of: entry) else { return }
        entries[index].acknowledged = true
        entries[index].snoozedUntil = nil
    }

    public mutating func snooze(_ entry: Entry, at now: Date = .now) {
        guard let index = entries.firstIndex(of: entry), !entry.acknowledged else { return }
        entries[index].snoozedUntil = now + 3600
    }

    public func due(_ kind: Kind, at now: Date = .now) -> Bool {
        entries.contains { $0.kind == kind && $0.due(at: now) }
    }

    public mutating func sent(_ kinds: [Kind], at now: Date = .now) {
        for index in entries.indices where kinds.contains(entries[index].kind) {
            entries[index].sent = now
        }
    }
}
