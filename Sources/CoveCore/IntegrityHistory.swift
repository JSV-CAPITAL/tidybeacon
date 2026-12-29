import CryptoKit
import Foundation

/// Only observations are persisted. The monitor cannot start, modify or quarantine an app.
public struct IntegrityHistory: Codable, Sendable {
    public struct Notice: Identifiable, Codable, Sendable {
        public let id: UUID
        public let date: Date
        public let app: String
        public let detail: String
    }

    private struct Evidence: Codable, Sendable {
        let bundleID: String
        let stamp: Stamp
        let plist: Stamp
        let executable: Stamp?
        let checkedAt: Date?
        let status: IntegrityRow.Status
        let signer: String?
        let team: String?
        var identity: String { [signer, team].compactMap { $0 }.joined(separator: " · ") }
    }

    // A quiet incremental pass does not reverify the last known signatures.
    struct Signatures: Codable, Sendable {
        var invalid = 0
        var untrusted = 0
        var other = 0
        var latestIssue: Date?
    }

    private(set) var signatures: Signatures?
    private var observed = [String: Evidence]()
    private var retry = Set<String>()
    private var helpers: StartupReport.Baseline?
    public private(set) var date: Date?
    public private(set) var fullCheck: Date?
    public private(set) var checked = 0
    public private(set) var unavailable = 0
    public private(set) var incompleteHelpers = false
    public private(set) var notices = [Notice]()

    public init() {}

    public static func load(_ data: Data) throws -> Self {
        guard data.count <= 2_000_000 else { throw CocoaError(.fileReadTooLarge) }
        let result = try JSONDecoder().decode(Self.self, from: data)
        guard result.observed.count <= 2000, result.notices.count <= 60 else { throw CocoaError(.fileReadCorruptFile) }
        return result
    }

    public func refreshing(applications: Applications, startup: StartupItems, verifier: AppIntegrity,
                           ignoring rules: IgnoreList, changes: MalwareChanges, full: Bool) throws -> Self {
        let inventory = try BackgroundItems(startup: startup, applications: applications, ignoring: rules, integrityOnly: true)
        var next = self
        let now = Date.now
        func record(_ name: String, _ detail: String) {
            next.notices.insert(Notice(id: UUID(), date: now, app: String(name.prefix(256)),
                                       detail: String(detail.prefix(512))), at: 0)
            if next.notices.count > 60 { next.notices.removeLast() }
        }
        let elapsed = now.timeIntervalSince(fullCheck ?? .distantPast)
        let sweep = full || changes.missedEvents || elapsed < 0 || elapsed >= 86_400
        guard inventory.installedApps.count <= 2000 else { throw CocoaError(.fileReadTooLarge) }
        next.checked = 0
        next.unavailable = inventory.skippedApps
        var present = Set<String>()
        for app in inventory.installedApps {
            try Task.checkCancellation()
            let key = Data(SHA256.hash(data: Data(app.url.path.utf8))).base64EncodedString()
            present.insert(key)
            let old = observed[key]
            guard sweep || retry.contains(key) || changes.contains(app.url) || old?.stamp != app.directoryStamp ||
                    old?.plist != app.plistStamp || old?.executable != app.executableStamp else { continue }
            let row = try verifier.check(app, in: applications)
            guard row.status != .unavailable else {
                next.retry.insert(key)
                next.unavailable += 1
                continue
            }
            next.retry.remove(key)
            next.checked += 1
            let value = Evidence(bundleID: app.bundleID, stamp: app.directoryStamp, plist: app.plistStamp,
                                 executable: app.executableStamp, checkedAt: now, status: row.status,
                                 signer: row.signer, team: row.teamID)
            if let old {
                if value.bundleID != old.bundleID {
                    record(app.name, "App identifier changed from \(old.bundleID) to \(value.bundleID).")
                }
                if old.status != value.status {
                    record(app.name, "Signature changed · \(row.detail)")
                } else if value.status == .verified && (old.team != value.team || old.signer != value.signer) {
                    record(app.name, "Signer changed · \(old.identity) → \(value.identity)")
                }
            } else if date != nil {
                let count = inventory.entries.lazy.filter { $0.owner == app.url }.count
                let components = count > 0 ? " · \(count) background components" : ""
                record(app.name, "First seen at this location\(components) · \(row.detail)")
            } else if value.status == .invalid || value.status == .untrusted {
                record(app.name, row.detail)
            }
            next.observed[key] = value
        }
        // Partial inventories cannot establish a removal. Keep earlier identities until a complete pass.
        if inventory.skippedApps == 0 { next.observed = next.observed.filter { present.contains($0.key) } }
        next.retry.formIntersection(present)
        guard next.observed.count <= 2000 else { throw CocoaError(.fileReadTooLarge) }

        var summary = Signatures()
        for key in present where !next.retry.contains(key) {
            guard let value = next.observed[key] else { continue }
            switch value.status {
            case .invalid: summary.invalid += 1
            case .untrusted: summary.untrusted += 1
            case .verified: continue
            default: summary.other += 1; continue
            }
            if let date = value.checkedAt, date <= now {
                summary.latestIssue = max(summary.latestIssue ?? date, date)
            }
        }
        next.signatures = summary

        let snapshot = inventory.reviewBaseline(replacing: helpers)
        next.incompleteHelpers = !inventory.canSaveBaseline
        if let snapshot {
            if let helpers {
                for entry in inventory.entries {
                    guard let owner = entry.owner, !rules.overlaps(entry.id),
                          let change = entry.change(from: helpers), change != .firstVerified else { continue }
                    let detail = "\(change.rawValue) · \(entry.kind)"
                    record(owner.deletingPathExtension().lastPathComponent,
                           entry.agent == nil ? "\(detail) · \(entry.label)" : detail)
                }
            }
            next.helpers = snapshot
        }
        // Partial checks can retain a previous comparison. Never retain standalone or excluded jobs in either case.
        next.helpers?.retainLaunchJobs(Set(inventory.entries.compactMap { $0.agent?.pathKey }))
        next.date = now
        if sweep { next.fullCheck = now }
        try Task.checkCancellation()
        return next
    }
}
