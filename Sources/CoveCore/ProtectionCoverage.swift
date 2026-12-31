import Foundation

/// Diagnostics never authorize a scan. Each rescan needs a current opt-in and fresh scope checks.
public struct ProtectionCoverage: Codable, Sendable {
    public enum Target: Hashable, Codable, Sendable {
        case quick, downloads, nestedDownloads, applications, integrity, folder(Data)

        public init?(_ scope: MalwareScope) {
            switch scope {
            case .quick: self = .quick
            case .downloads(_, let nested): self = nested ? .nestedDownloads : .downloads
            case .applications: self = .applications
            case .watched(let folder, _): self = folder.target
            case .custom, .full: return nil
            }
        }

        public var title: String {
            switch self {
            case .quick: "Quick Scan"
            case .downloads: "Downloads"
            case .nestedDownloads: "Downloads and subfolders"
            case .applications: "Applications"
            case .integrity: "App Integrity"
            case .folder: "Additional folder"
            }
        }
    }

    public enum Outcome: String, Codable, Sendable {
        case complete, viaQuick, interrupted, access, limit, engine, skipped, unfinished, comparison, failed
        case missing, stale, signatures, invalidFolder, clock, ignored, continuing

        public var isComplete: Bool { self == .complete || self == .viaQuick }

        public var message: String {
            switch self {
            case .complete: "Check completed"
            case .viaQuick: "Covered by Quick Scan"
            case .interrupted: "Interrupted before completion. Progress stops at the last saved batch."
            case .continuing: "Partial · More batches to check"
            case .access: "Incomplete access or changed items. Check permissions and retry."
            case .limit: "Scan limit reached. Choose a smaller scope."
            case .engine: "Unreliable scanner result. Update signatures and run the self-test."
            case .skipped: "Partial coverage. Some items were excluded or couldn’t be scanned."
            case .unfinished: "Incomplete downloads. Retry when transfers finish."
            case .comparison: "Incomplete app or helper comparison. Review App Integrity and Background Items."
            case .failed: "Check failed. Review access and retry."
            case .missing: "ClamAV missing. Install it and choose Check Again."
            case .stale: "Signatures are over seven days old. Update signatures."
            case .signatures: "Missing or invalid signatures. Update signatures."
            case .invalidFolder: "Folder unavailable, replaced or ignored. Review access or choose it again."
            case .clock: "Invalid checkpoint. Check the clock and review monitoring settings."
            case .ignored: "Excluded by the Ignore List."
            }
        }

        public static func engineIssue(installed: Bool, signatures: MalwareScanner.Signatures) -> Self? {
            guard installed else { return .missing }
            switch signatures {
            case .current: return nil
            case .stale: return .stale
            case .inaccessible: return .access
            case .missing, .invalid: return .signatures
            }
        }

        public init(_ report: MalwareReport) {
            if report.accessIssue { self = .access }
            else if report.engineWarning { self = .engine }
            else if report.continuation != nil { self = .continuing }
            else if report.truncated { self = .limit }
            else if report.retriesUnfinished || report.skipCounts[.unfinished] != nil { self = .unfinished }
            else { self = report.partial ? .skipped : .complete }
        }
    }

    public enum State: String, Sendable {
        case disabled = "Off", checking = "Checking", unavailable = "Unavailable"
        case incomplete = "Incomplete", delayed = "Delayed", pending = "Pending", active = "Active"

        public static func assess(enabled: Bool, checking: Bool, available: Bool, gap: Bool,
                                  queued: Bool, overdue: Bool, latest: Outcome?) -> Self {
            if !enabled { return .disabled }
            if !available { return .unavailable }
            if checking { return .checking }
            if gap || latest?.isComplete == false { return .incomplete }
            if overdue { return .delayed }
            if queued || latest == nil { return .pending }
            return .active
        }
    }

    /// Prioritize missed events and interrupted sweeps before routine checks. Preserve ties.
    public static func priority(_ latest: Entry?, gap: Bool, changes: Bool, continuing: Bool) -> Int {
        if gap || latest?.outcome == .interrupted { return 0 }
        if changes { return 1 }
        if continuing || latest?.outcome == .continuing { return 2 }
        return latest?.outcome.isComplete == true ? 4 : 3
    }

    public struct Entry: Codable, Sendable {
        public let target: Target
        public let date: Date
        public let outcome: Outcome
        public let lastSuccess: Date?
        public let checked: Int?
        public let alerts: Int
        public let skipped: Int?
    }

    private var recent: [Entry] = []
    public init() {}

    private static let lifetime: TimeInterval = 31 * 86_400

    public func entries(at now: Date = .now) -> [Entry] {
        recent.prefix(12).filter { (0...Self.lifetime).contains(now.timeIntervalSince($0.date)) }
    }

    public mutating func record(_ target: Target, report: MalwareReport, at now: Date = .now) {
        record(target, .init(report), checked: report.priorChecked + report.checked,
               alerts: report.priorAlerts + report.findings.count, skipped: report.priorSkipped + report.skipped, at: now)
    }

    /// Save an interruption before starting work so a crash never looks like a completed check.
    public mutating func record(_ target: Target, _ outcome: Outcome, checked: Int? = nil,
                                alerts: Int = 0, skipped: Int? = nil, at now: Date = .now) {
        recent = entries(at: now)
        let previous = recent.first { $0.target == target }?.lastSuccess
        let success = previous.flatMap { (0...Self.lifetime).contains(now.timeIntervalSince($0)) ? $0 : nil }
        if recent.first?.target == target, recent.first?.outcome == .interrupted, outcome != .interrupted {
            recent.removeFirst()
        }
        recent.insert(Entry(target: target, date: now, outcome: outcome, lastSuccess: outcome.isComplete ? now : success,
                            checked: checked, alerts: alerts, skipped: skipped), at: 0)
        if recent.count > 12 {
            // Keep a quiet folder or monthly Quick Scan visible through frequent Downloads checks.
            var seen = Set<Target>()
            var duplicate: Int?
            for index in recent.indices where !seen.insert(recent[index].target).inserted { duplicate = index }
            recent.remove(at: duplicate ?? recent.count - 1)
        }
    }
}

public extension MalwareScanner {
    func rescanScope(_ target: ProtectionCoverage.Target, enabled: Set<ProtectionCoverage.Target>,
                     folders: [WatchedFolder], ignoring rules: IgnoreList) -> MalwareScope? {
        guard enabled.contains(target) else { return nil }
        switch target {
        case .quick: return .quick
        case .integrity: return nil
        case .applications:
            guard applicationRoots.contains(where: { !rules.contains($0) && directoryInfo($0) != nil }) else { return nil }
            return .applications(since: .distantPast)
        case .downloads, .nestedDownloads:
            let root = home.appending(path: "Downloads")
            guard !rules.contains(root), WatchedFolder.allowed(root, home: home) else { return nil }
            return .downloads(since: .distantPast, recursive: target == .nestedDownloads)
        case .folder:
            guard let folder = folders.first(where: { $0.target == target }),
                  folder.valid(home: home, ignoring: rules) else { return nil }
            return .watched(folder, since: .distantPast)
        }
    }
}
