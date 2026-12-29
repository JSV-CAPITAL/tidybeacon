import CryptoKit
import Foundation

/// Automatic launch-job checks share a private comparison. Manual review uses its own baseline.
public struct StartupMonitor: Codable, Sendable {
    public typealias Change = StartupReport.Baseline.Change
    public struct Event: Codable, Sendable {
        public let date: Date
        public let incomplete: Bool
        public let unverified: Int
        fileprivate let changes: [String: [Change]]

        public var explanation: String {
            var details = [String]()
            for reason in [Change.new, .changed, .arguments, .schedule, .executable, .firstVerified] {
                let count = changes.values.filter { $0.contains(reason) }.count
                if count > 0 { details.append("\(reason.rawValue) · \(count)") }
            }
            if incomplete { details.append("Incomplete inventory. Check access and retry. No baseline was replaced.") }
            if unverified > 0 { details.append("Executable identity unavailable · \(unverified)") }
            return details.joined(separator: "\n")
        }
    }

    let id: UUID
    public internal(set) var afterQuit = false
    public private(set) var date: Date?
    public private(set) var checked = 0
    public private(set) var incomplete = false
    public private(set) var unverified = 0
    public private(set) var event: Event?
    private var baseline: StartupReport.Baseline?
    private var scope: Data?
    private var gaps = Set<String>()

    init() { id = UUID() }

    var valid: Bool {
        (0...2_000).contains(checked) && gaps.count <= 2_000 && unverified == gaps.count &&
        gaps.allSatisfy { $0.utf8.count == 44 } && baseline?.validForMonitor != false &&
        (scope?.count ?? 32) == 32 && (event?.changes.count ?? 0) <= 2_000 &&
        event?.changes.allSatisfy { $0.key.utf8.count == 44 && (1...4).contains($0.value.count) } != false
    }

    /// Do not attach an earlier alert to a changed or newly substituted item.
    public func reasons(for item: StartupItem) -> [Change] {
        guard let reasons = event?.changes[item.pathKey], let baseline,
              baseline.changes(for: item).isEmpty, (item.executable == nil) == gaps.contains(item.pathKey)
        else { return [] }
        return reasons
    }

    mutating func observe(_ report: StartupReport, ignoring rules: IgnoreList, at now: Date) {
        let priorFailure = incomplete
        let priorGaps = gaps
        var changes = [String: [Change]]()
        if let next = report.baseline() {
            let filter = Data(SHA256.hash(data: Data(rules.paths.joined(separator: "\0").utf8)))
            gaps = []
            for item in report.items {
                if item.executable == nil { gaps.insert(item.pathKey) }
                guard let baseline else {
                    if priorFailure { changes[item.pathKey] = [.firstVerified] }
                    continue
                }
                guard scope == filter else { continue }
                var reasons = baseline.changes(for: item)
                if priorFailure && reasons == [.new] { reasons = [.firstVerified] }
                if !reasons.isEmpty { changes[item.pathKey] = reasons }
            }
            checked = report.items.count
            unverified = gaps.count
            incomplete = false
            if scope != filter { event = nil }
            scope = filter
            baseline = next
        } else {
            incomplete = true
            checked = 0
        }
        date = now
        if !changes.isEmpty || (incomplete && !priorFailure) || !gaps.isSubset(of: priorGaps) {
            event = Event(date: now, incomplete: incomplete, unverified: unverified, changes: changes)
        }
    }
}
