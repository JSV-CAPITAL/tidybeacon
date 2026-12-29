import Foundation

public enum HealthSignal: String, CaseIterable, Sendable {
    case storage = "Low disk space"
    case cpu = "Sustained CPU load"
    case thermal = "High thermal load"
    case memory = "Memory pressure"
}

public struct HealthWatch: Sendable {
    public private(set) var active: [HealthSignal: Date] = [:]
    private var announced: Set<HealthSignal> = []
    private var previous: Date?
    private var highCPU: Date?
    private var previousLimit: StorageReserve?

    public init() {}

    public mutating func sample(at now: Date, freeBytes: Int64?, reserve: StorageReserve,
                                cpu: Double?, thermal: ProcessInfo.ThermalState, memoryWarning: Bool) {
        let recovering = active[.storage] != nil && previousLimit == reserve
        let threshold = recovering ? reserve.recovery : reserve.bytes
        set(.storage, freeBytes.map { $0 >= 0 && $0 < threshold } ?? false, at: now)
        previousLimit = reserve
        set(.thermal, thermal == .serious || thermal == .critical, at: now)
        set(.memory, memoryWarning, at: now)

        // A gap in samples (including sleep) cannot establish sustained load.
        if let previous, !(0...10).contains(now.timeIntervalSince(previous)) {
            highCPU = nil
            set(.cpu, false, at: now)
        }
        previous = now
        if let cpu, cpu <= 1, cpu >= 0.90 {
            let start = highCPU ?? now
            highCPU = start
            if now.timeIntervalSince(start) >= 60 { set(.cpu, true, at: now) }
        } else {
            highCPU = nil
            if let cpu, cpu > 0.80, cpu < 0.90 { return }
            set(.cpu, false, at: now)
        }
    }

    private mutating func set(_ issue: HealthSignal, _ detected: Bool, at now: Date) {
        if detected {
            if active[issue] == nil { active[issue] = now }
        } else {
            active[issue] = nil
            announced.remove(issue)
        }
    }

    // Once per episode, at most once per signal per hour across launches.
    public func notices(at now: Date, pausedUntil: Date, lastSent: [String: Date]) -> [HealthSignal] {
        guard now >= pausedUntil else { return [] }
        return HealthSignal.allCases.filter { issue in
            guard active[issue] != nil, !announced.contains(issue) else { return false }
            guard let last = lastSent[issue.rawValue] else { return true }
            return now.timeIntervalSince(last) >= 3600
        }
    }

    public mutating func didPost(_ issues: [HealthSignal]) {
        announced.formUnion(issues.filter { active[$0] != nil })
    }
}

/// Only recognizes routes posted by TidyBeacon. Receipt of a notification never triggers a scan or quit.
public enum HealthDestination: Equatable, Sendable {
    case health, inbox, storage, devices, recovery, updates, malware, integrity, startup, app(UUID?)

    public init?(notification: String, incident: String?) {
        switch notification {
        case "diskcove.health": self = .health
        case "diskcove.inbox": self = .inbox
        case "diskcove.trashReminder": self = .recovery
        case "diskcove.deviceSpace", "diskcove.deviceBattery": self = .devices
        case "diskcove.rapidStorage", "diskcove.growth", "diskcove.storage": self = .storage
        case "diskcove.versions", "diskcove.updateReminder": self = .updates
        case "diskcove.integrity": self = .integrity
        case "diskcove.startup": self = .startup
        case "diskcove.malware", "diskcove.malwareUnavailable", "diskcove.signatures": self = .malware
        case "diskcove.appLoad": self = .app(nil)
        default:
            guard notification.hasPrefix("diskcove.appLoad.") else { return nil }
            self = .app(incident.flatMap(UUID.init(uuidString:)))
        }
    }
}
