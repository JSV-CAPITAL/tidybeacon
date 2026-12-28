import Foundation

/// A local explanation of the evidence we have, without treating unobserved checks as passing.
public struct MacHealth: Sendable {
    public enum Signal: String, CaseIterable, Sendable {
        // Within each severity, prioritize hardware and safety before routine maintenance.
        case drive = "Startup drive"
        case malware = "Malware review"
        case thermal = "Thermal state"
        case storage = "Free space"
        case memory = "Memory pressure"
        case battery = "Battery condition"
        case protection = "Protection monitoring"
        case integrity = "App integrity"
        case cpu = "CPU load"
        case processes = "Running apps"
        case growth = "Storage growth"
        case updates = "App updates"

        var lifetime: TimeInterval {
            switch self {
            case .cpu, .thermal, .memory: 10
            case .processes: 15
            case .storage, .growth: 45
            case .protection: 300
            case .drive, .battery, .malware, .integrity, .updates: 86_400
            }
        }
    }

    public enum State: String, Sendable {
        case urgent = "Priority"
        case review = "Review"
        case measured = "Checked"
        case partial = "Partial"
        case unknown = "Unavailable"
        case stale = "Out of date"
        case off = "Off"
        case optional = "Not checked"
    }

    public struct Item: Identifiable, Sendable {
        public let id: Signal
        public let state: State
        public let observed: Date?
        public let evidence: String
        public let guidance: String
        public let action: String
        public var needsReview: Bool { state == .urgent || state == .review }

        public init(_ id: Signal, _ state: State, at date: Date?, evidence: String,
                    guidance: String, action: String) {
            self.id = id
            self.state = state
            observed = date
            self.evidence = evidence
            self.guidance = guidance
            self.action = action
        }

        fileprivate func checked(at now: Date) -> Self {
            guard state != .off, state != .optional, state != .unknown, state != .stale else { return self }
            guard let observed, observed <= now else {
                return Self(id, .unknown, at: nil, evidence: "No reliable reading time.",
                            guidance: "Check again for a current reading.", action: action)
            }
            guard now.timeIntervalSince(observed) > id.lifetime else { return self }
            return Self(id, .stale, at: observed, evidence: "Earlier reading · \(evidence)",
                        guidance: "Check again before relying on this result.", action: action)
        }
    }

    public let items: [Item]
    public let actions: [Item]
    public let improvements: [Change]

    public init(_ readings: [Item], at now: Date, changes: Changes = .init()) {
        let bySignal = Dictionary(readings.map { ($0.id, $0.checked(at: now)) }, uniquingKeysWith: { _, last in last })
        let items = Signal.allCases.compactMap { bySignal[$0] }
        self.items = items
        actions = items.filter { $0.state == .urgent } + items.filter { $0.state == .review }
        improvements = items.compactMap { item in
            guard item.state == .measured, let change = changes.recent[item.id],
                  (0...900).contains(now.timeIntervalSince(change.date)),
                  let observed = item.observed, observed >= change.date else { return nil }
            return change
        }.sorted { $0.date > $1.date }
    }

    public var headline: String {
        if let first = actions.first {
            let suffix = actions.count > 1 ? " +\(actions.count - 1)" : ""
            return "\(first.id.rawValue) · \(first.state.rawValue)\(suffix)"
        }
        let measured = items.filter { $0.state == .measured }.count
        if measured == 0 { return "Awaiting readings" }
        return "No alerts in \(measured) \(measured == 1 ? "check" : "checks")"
    }

    public var coverage: String {
        let checked = items.filter { $0.needsReview || $0.state == .measured }.count
        let stale = items.filter { $0.state == .stale }.count
        let limited = items.filter { $0.state == .unknown || $0.state == .partial }.count
        let optional = items.count - checked - stale - limited
        return "\(checked) current · \(stale) out of date · \(limited) limited · \(optional) optional or off"
    }

    public struct Change: Identifiable, Sendable {
        public let id: Signal
        public let before: String
        public let after: String
        public let date: Date
    }

    /// Session only. Compare adjacent confirmed readings for the same threshold and source.
    /// The disappearance of an incident, file, update offer or detection cannot establish recovery.
    public struct Changes: Sendable {
        private var previous = [Signal: Item]()
        fileprivate var recent = [Signal: Change]()
        private var storageLimit: StorageReserve?
        private var storageVolume: UUID?
        public init() {}

        public mutating func observe(_ live: [Item], reserve: StorageReserve, volume: UUID?, at now: Date) {
            let current = MacHealth(live, at: now)
            for id in [Signal.storage, .cpu, .thermal, .memory] {
                if id == .storage, storageLimit != reserve || volume == nil || storageVolume != volume {
                    storageVolume = volume
                    storageLimit = reserve
                    previous[id] = nil
                    recent[id] = nil
                }
                guard let item = current.items.first(where: { $0.id == id }), let date = item.observed,
                      item.needsReview || item.state == .measured else {
                    previous[id] = nil
                    recent[id] = nil
                    continue
                }
                let old = previous.updateValue(item, forKey: id)
                if item.needsReview { recent[id] = nil }
                guard let old, let prior = old.observed else { continue }
                let gap = date.timeIntervalSince(prior)
                if gap == 0, item.state == old.state { continue }
                guard gap > 0, gap <= id.lifetime else { recent[id] = nil; continue }
                if old.needsReview && item.state == .measured {
                    recent[id] = Change(id: id, before: old.evidence, after: item.evidence, date: date)
                }
            }
        }
    }
}

extension MacHealth {
    /// HealthWatch owns the duration and recovery thresholds. A single CPU spike isn't an incident.
    public static func live(alerts: Set<HealthSignal>, cpu: Double?, heat: ProcessInfo.ThermalState?,
                            pressure: CarePerformance.Pressure, sampleDate: Date?, free: Int64?,
                            diskDate: Date?, reserve: StorageReserve) -> [Item] {
        var rows = [Item]()
        let space = free.flatMap { $0 >= 0 ? $0 : nil }
        let low = alerts.contains(.storage)
        rows.append(Item(.storage, space == nil ? .unknown : low ? .review : .measured, at: diskDate,
                         evidence: space.map { $0.formatted(.byteCount(style: .file)) + " available" } ?? "Space unavailable.",
                         guidance: "Target \(reserve.label). The alert clears at \(reserve.recoveryLabel). Review storage before removing files.",
                         action: "Review storage"))
        let load = cpu.flatMap { (0...1).contains($0) ? $0 : nil }
        rows.append(Item(.cpu, load == nil ? .unknown : alerts.contains(.cpu) ? .review : .measured, at: sampleDate,
                         evidence: load?.formatted(.percent.precision(.fractionLength(0))) ?? "No current CPU sample.",
                         guidance: "Alerts after one minute at 90% or higher and clears at 80%. Review demanding tasks.",
                         action: "Running Apps"))
        let thermal: (State, String)
        switch heat {
        case .critical: thermal = (.urgent, "Critical")
        case .serious: thermal = (.review, "Serious")
        case .fair: thermal = (.measured, "Fair")
        case .nominal: thermal = (.measured, "Normal")
        default: thermal = (.unknown, "No thermal reading.")
        }
        rows.append(Item(.thermal, thermal.0, at: sampleDate, evidence: thermal.1,
                         guidance: "macOS reports thermal load. Pause demanding tasks if it is serious or critical.",
                         action: "Running Apps"))
        let memory: State = switch pressure {
        case .normal: .measured
        case .warning: .review
        case .critical: .urgent
        case .unknown: .unknown
        }
        rows.append(Item(.memory, memory, at: sampleDate,
                         evidence: pressure == .unknown ? "Waiting for a macOS pressure event." : pressure.rawValue,
                         guidance: "When pressure rises, save your work and review memory-intensive apps.",
                         action: "Running Apps"))
        return rows
    }

    public static func drive(_ stores: [DiskDiagnostics.Store.Status], at date: Date) -> Item {
        let failing = stores.filter { $0 == .failing }.count
        let verified = stores.filter { $0 == .verified }.count
        let state: State = failing > 0 ? .urgent : verified == 0 ? .unknown : verified < stores.count ? .partial : .measured
        let detail = failing > 0 ? "SMART reported a failing drive." :
            verified == 0 ? "SMART information unavailable or unsupported." : "SMART verified on \(verified) of \(stores.count) drives."
        return Item(.drive, state, at: date, evidence: detail,
                    guidance: failing > 0 ? "Back up your files and arrange service before cleanup." :
                        "Drive self-reports are limited. Keep a current backup.", action: "Disk Health")
    }

    public static func battery(_ profile: BatteryHealth?, at date: Date) -> Item {
        let condition = profile?.condition
        let state: State = switch condition?.lowercased() {
        case "normal": .measured
        case "service recommended", "service battery", "replace soon", "replace now": .review
        default: .unknown
        }
        let detail = [condition, profile?.capacity.map { "\($0)% maximum capacity" },
                      profile?.cycles.map { "\($0) cycles" }].compactMap { $0 }.joined(separator: " · ")
        return Item(.battery, state, at: date, evidence: detail.isEmpty ? "Battery condition unavailable." : detail,
                    guidance: "Use the macOS battery condition to decide whether to seek service. Charge level alone can’t establish battery health.",
                    action: "Battery details")
    }
}

extension MacHealth {
    /// The helper retains pending alerts across unrelated checks and even after it is switched off.
    public static func pendingMalware(_ observations: [Date], helperCount: Int,
                                      lastFlaggedAt: Date?, at now: Date) -> Item? {
        guard !observations.isEmpty || helperCount > 0 else { return nil }
        var dates = observations
        if helperCount > 0, let lastFlaggedAt { dates.append(lastFlaggedAt) }
        let latest = dates.filter { $0 <= now }.max()
        var sources = [String]()
        if !observations.isEmpty { sources.append("\(observations.count) in Malware Scan") }
        if helperCount > 0 { sources.append("\(helperCount) reported by the helper") }
        return Item(.malware, latest == nil ? .unknown : .urgent, at: latest,
                    evidence: "Pending ClamAV findings · " + sources.joined(separator: " · "),
                    guidance: "Time refers to the latest known detection. Recheck before taking action.",
                    action: "Malware Scan").checked(at: now)
    }

    public static func signatures(report: IntegrityReport?, monitoring: Bool, history: IntegrityHistory,
                                  manualEnabled: Bool, problem: String? = nil,
                                  helper: BackgroundProtection.Status? = nil, at now: Date) -> Item {
        let action = "App Integrity"
        let guidance = "Review signing changes separately from malware findings."
        var readings = [Item]()
        func add(_ state: State, _ date: Date?, _ detail: String) {
            readings.append(Item(.integrity, state, at: date, evidence: detail,
                                 guidance: guidance, action: action).checked(at: now))
        }
        if let report {
            let flagged = report.rows.filter { $0.status == .invalid || $0.status == .untrusted }.count
            let verified = report.rows.filter { $0.status == .verified }.count
            let limited = report.skipped > 0 || report.rows.isEmpty || verified != report.rows.count
            add(flagged > 0 ? .review : limited ? .partial : .measured, report.date,
                "\(verified) of \(report.rows.count) verified · \(flagged) invalid or untrusted · \(report.skipped) skipped")
        }
        if monitoring {
            if let date = history.date {
                if let counts = history.signatures, counts.invalid > 0 || counts.untrusted > 0 {
                    add(counts.latestIssue == nil ? .unknown : .review, counts.latestIssue,
                        "Monitor · \(counts.invalid) invalid · \(counts.untrusted) untrusted · \(history.unavailable) unavailable")
                } else {
                    let limited = history.unavailable > 0 || history.incompleteHelpers || history.checked == 0 ||
                        history.signatures?.other != 0 || history.fullCheck != date
                    add(limited ? .partial : .measured, date,
                        "Last monitor pass · \(history.checked) checked · \(history.unavailable) unavailable")
                }
            }
            if let helper, helper.integrityChanges > 0 {
                add(helper.lastIntegrityChange == nil ? .unknown : .review, helper.lastIntegrityChange,
                    "The background helper reported signing changes.")
            }
            if let problem { add(.review, now, problem) }
        }
        // Partial passes cannot clear a current alert. A later complete check can supersede it.
        let current = readings.filter { $0.needsReview || $0.state == .measured }
        let candidates = current.contains(where: \.needsReview) ? current : readings
        return candidates.max { a, b in
            if a.observed == b.observed { return !a.needsReview && b.needsReview }
            return (a.observed ?? .distantPast) < (b.observed ?? .distantPast)
        } ?? Item(.integrity, manualEnabled || monitoring ? .optional : .off, at: nil,
                  evidence: "No signature results available.", guidance: guidance, action: action)
    }
}
