import CryptoKit
import Darwin
import Foundation

/// One scheduled pass while the main app is closed. Only the app changes consent.
/// The helper shares bounded watch progress. Only the foreground app acknowledges its own events.
public struct BackgroundProtection: Sendable {
    public enum Mode: String, Codable, Sendable { case off, enabled, paused }
    public enum ProtocolError: Error { case incompatible }
    private static let revision = 12

    /// Compare two helper checks, never extrapolate the app's short live trend across sleep.
    public struct DiskComparison: Codable, Sendable {
        let fingerprint: Data
        static func key(_ volume: UUID, _ total: Int64, _ reserve: Int64) -> Data {
            Data(SHA256.hash(data: Data("\(volume.uuidString):\(total):\(reserve)".utf8)))
        }
        public private(set) var drop: Int64?
        public private(set) var minutes: Double?
        public private(set) var reserveMinutes: Double?
        var rapid: Bool {
            guard let drop, let minutes, (10...30).contains(minutes) else { return false }
            return drop >= 2 * 1_073_741_824 && Double(drop) / minutes >= 100_000_000
        }
        public var warning: Bool? {
            guard drop != nil, let minutes, (10...30).contains(minutes) else { return nil }
            return rapid || reserveMinutes != nil
        }

        fileprivate init?(volume: UUID?, total: Int64?, free: Int64?, reserve: StorageReserve,
                          date: Date, previous: Status?) {
            guard let volume, let total, total > 0, let free, (0...total).contains(free) else { return nil }
            fingerprint = Self.key(volume, total, reserve.bytes)
            guard let previous, previous.disk?.fingerprint == fingerprint,
                  let before = previous.freeBytes, (0...total).contains(before) else { return }
            let elapsed = date.timeIntervalSince(previous.date) / 60
            guard (10...30).contains(elapsed) else { return }
            drop = max(0, before - free)
            minutes = elapsed
            // Two consecutive losses, using the slower interval to dampen short spikes.
            guard free > reserve.bytes, let last = previous.disk, let loss = last.drop,
                  let duration = last.minutes, (10...30).contains(duration) else { return }
            let pace = min(Double(loss) / duration, Double(before - free) / elapsed)
            guard pace >= 50_000_000 else { return }
            let remaining = Double(free - reserve.bytes) / pace
            if remaining <= 60 { reserveMinutes = remaining }
        }
    }

    public struct Alert: Codable, Sendable, Equatable, Identifiable {
        public enum State: String, Codable, Sendable {
            case pending = "Pending review"
            case confirmed = "Confirmed by recheck"
            case acknowledged = "Acknowledged"
            case resolved = "Resolved by recheck"
        }
        public let id: UUID
        public let target: ProtectionCoverage.Target
        public let date: Date
        public let count: Int
        public fileprivate(set) var state: State
        public var outstanding: Bool { state == .pending || state == .confirmed }
        fileprivate let scope: Data

        // An added exclusion or a replacement root can hide the originally flagged file.
        fileprivate static func fingerprint(_ target: ProtectionCoverage.Target, scanner: MalwareScanner,
                                            rules: IgnoreList) -> Data {
            var roots = [URL]()
            switch target {
            case .applications: roots = scanner.applicationRoots
            case .downloads, .nestedDownloads: roots = [scanner.home.appending(path: "Downloads")]
            case .quick: roots = ["Downloads", "Library/LaunchAgents"].map { scanner.home.appending(path: $0) }
            case .folder, .integrity: break // Folder targets already bind the selected directory.
            }
            let keys = roots.map { url -> String in
                guard let info = directoryInfo(url) else { return "-" }
                let stamp = Stamp(info)
                return "\(stamp.device):\(stamp.inode):\(stamp.birth):\(stamp.birthNanos)"
            }
            return Data(SHA256.hash(data: Data((keys + rules.paths).joined(separator: "\0").utf8)))
        }
    }

    public enum SignatureIssue: String, Codable, Sendable {
        case expiring, unavailable, missingTools, approval, interrupted, failed, clock

        public var message: String {
            switch self {
            case .expiring: "ClamAV signatures were within a day of expiry. Check for updates."
            case .unavailable: "ClamAV or current signatures were unavailable. Check the scanner and update signatures."
            case .missingTools: "ClamAV or freshclam was missing. Check the installation."
            case .approval: "Couldn’t verify helper approval. Check Login Items."
            case .interrupted: "Signature refresh was interrupted. Check for updates."
            case .failed: "Signature refresh failed. Verify ClamAV and the network connection."
            case .clock: "Check the Mac’s clock before retrying signature updates."
            }
        }
    }

    public struct Status: Codable, Sendable {
        public let date: Date
        fileprivate var writerRevision: Int?
        public var compatible: Bool { writerRevision == BackgroundProtection.revision }
        public var awaitingReport: Bool { writerRevision == nil }
        fileprivate var uptime: TimeInterval?
        fileprivate var baseline: [StorageTrend.Measurement]?
        fileprivate var resourceBaseline: [BackgroundResources]?
        public var measuredFolders: Set<TrackedFolder> { Set((baseline ?? []).map(\.folder)) }
        public fileprivate(set) var folderIssues: [TrackedFolder: SpaceInventory.CoverageIssue]?
        fileprivate var surveys: [TrackedFolder: FolderSurvey]?
        public func progress(in folder: TrackedFolder, at now: Date = .now) -> (entries: Int, started: Date)? {
            guard let batch = surveys?[folder]?.retained(at: now)?.batch else { return nil }
            return (batch.entries, batch.started)
        }
        public func recentSurvey(in folder: TrackedFolder, at now: Date = .now)
            -> (bytes: Int64, started: Date, ended: Date, change: Int64?)? {
            guard let survey = surveys?[folder]?.retained(at: now), let latest = survey.latest,
                  latest.ended <= now else { return nil }
            return (latest.bytes, latest.started, latest.ended, survey.previous.map { latest.bytes - $0.bytes })
        }
        // Two consecutive incomplete attempts can justify suggesting a narrower test.
        public fileprivate(set) var repeatedGaps: Set<TrackedFolder>?
        // Keep the time of a complete check for guidance only. Never use it to fill a missing baseline.
        fileprivate var lastComplete: [TrackedFolder: Date]?
        public func lastMeasurement(_ folder: TrackedFolder, at now: Date = .now) -> Date? {
            let sample = measuredFolders.contains(folder) ? date : lastComplete?[folder]
            guard let sample, (0..<604_800).contains(now.timeIntervalSince(sample)) else { return nil }
            return sample
        }
        public fileprivate(set) var disk: DiskComparison?
        // nil requires a new baseline. Never import a reading from before consent or clearing.
        fileprivate var losses: [StorageTimeline.BackgroundDrop]?
        public var oldestLoss: Date? {
            let hasReading = baseline != nil || folderIssues != nil || resourceBaseline != nil
            let firstSurvey = surveys?.values.compactMap(\.oldest).min()
            return [losses?.last?.id, hasReading ? date : nil, lastComplete?.values.min(), firstSurvey].compactMap { $0 }.min()
        }
        public func diskHistory(at now: Date = .now) -> [StorageTimeline.BackgroundDrop] {
            losses?.filter { $0.retained(at: now) } ?? []
        }
        public fileprivate(set) var freeBytes: Int64?
        public fileprivate(set) var lowSpace = false
        public fileprivate(set) var thermalWarning = false
        public fileprivate(set) var integrityChecked: Int?
        public fileprivate(set) var integrityChanges = 0
        public fileprivate(set) var lastIntegrityCheck: Date?
        public fileprivate(set) var lastIntegrityChange: Date?
        public fileprivate(set) var watchCount = 0
        public fileprivate(set) var checkedFiles = 0
        public fileprivate(set) var lastQuickScan: Date?
        public fileprivate(set) var flagged = 0
        public fileprivate(set) var lastFlaggedAt: Date?
        public fileprivate(set) var engineUnavailable = false
        public fileprivate(set) var signatureIssue: SignatureIssue?
        public var needsCoverageReview: Bool { incomplete || signatureIssue != nil }
        public fileprivate(set) var incomplete = false
        public fileprivate(set) var coverage: ProtectionCoverage?
        fileprivate var alerts: [Alert]?
        fileprivate var unassigned: Bool?
        public var reviews: [Alert] { alerts ?? [] }
        public var hasUnassignedAlerts: Bool { unassigned ?? (flagged > 0 && alerts == nil) }

        fileprivate init(date: Date, keepingAlertsFrom previous: Status?) {
            self.date = date
            flagged = previous?.flagged ?? 0
            lastFlaggedAt = previous?.lastFlaggedAt
            integrityChanges = previous?.integrityChanges ?? 0
            lastIntegrityChange = previous?.lastIntegrityChange
            alerts = previous?.alerts
            unassigned = previous?.hasUnassignedAlerts
        }

        fileprivate mutating func note(_ target: ProtectionCoverage.Target, count: Int, scope: Data) {
            var items = reviews.filter { $0.target != target }
            if items.count >= 12 {
                let retired = items.remove(at: items.lastIndex(where: { !$0.outstanding }) ?? items.count - 1)
                if retired.outstanding { unassigned = true }
            }
            items.insert(Alert(id: UUID(), target: target, date: date, count: count, state: .pending, scope: scope), at: 0)
            alerts = items
        }
    }

    private struct Watch: Codable {
        var through: Date?
        var batch: WatchBatch?
        var fingerprint: Data?
        var restarts: Int?

        func advanced(_ report: MalwareReport, started: Date, fingerprint: Data) -> Watch {
            let retry = report.needsRetry || (report.retriesUnfinished && report.continuation == nil)
            let next = retry ? nil : report.continuation
            let restarted = retry || (batch != nil && next != nil && batch?.started != next?.started)
            let count = restarted ? min(98, max(0, restarts ?? 0)) + 1 : 0
            return Watch(through: retry || next != nil ? through : report.scanStarted ?? started,
                         batch: next, fingerprint: fingerprint, restarts: count)
        }
    }

    public struct Handoff: Sendable {
        public let scope: MalwareScope
        public let batch: WatchBatch?
        public let restarts: Int
        fileprivate let fingerprint: Data
        fileprivate let stamp: Stamp
    }

    /// Only active, opted-in folder watches can exchange progress. Never import event acknowledgements.
    public func handoff(for scope: MalwareScope, scanner: MalwareScanner, ignoring rules: IgnoreList,
                        now: Date = .now) throws -> Handoff? {
        guard scanner.home == home, let target = ProtectionCoverage.Target(scope) else { return nil }
        let saved = try read()
        guard saved.record.mode == .enabled, let stamp = saved.stamp else { return nil }
        let key = Alert.fingerprint(target, scanner: scanner, rules: rules)
        let prior = saved.record.watches?[target]
        let watch = prior?.fingerprint == key ? prior : nil
        func lowerBound(_ anchor: Date) -> Date {
            guard let date = watch?.through, date <= now else { return anchor }
            return max(date, anchor)
        }
        let effective: MalwareScope
        switch scope {
        case .downloads(let since, let recursive):
            guard since <= now, !rules.contains(home.appending(path: "Downloads")) else { return nil }
            effective = .downloads(since: lowerBound(since), recursive: recursive)
        case .watched(let folder, let since):
            guard since <= now, folder.valid(home: home, ignoring: rules) else { return nil }
            effective = .watched(folder, since: lowerBound(since))
        default: return nil
        }
        return Handoff(scope: effective, batch: watch?.batch, restarts: watch?.restarts ?? 0,
                       fingerprint: key, stamp: stamp)
    }

    public func finish(_ handoff: Handoff, report: MalwareReport, started: Date) throws {
        guard let target = ProtectionCoverage.Target(handoff.scope), ProtectionCoverage.Target(report.scope) == target
        else { throw SupportFile.Failure.stale }
        try update { record, stamp in
            guard stamp == handoff.stamp, record.mode == .enabled else { throw SupportFile.Failure.stale }
            if record.watches == nil { record.watches = [:] }
            let prior = record.watches?[target]
            let watch = prior?.fingerprint == handoff.fingerprint ? prior : nil
            record.watches?[target] = (watch ?? Watch()).advanced(report, started: started, fingerprint: handoff.fingerprint)
        }
    }

    private struct Record: Codable {
        var mode = Mode.off
        // Only an explicitly approved after-quit refresh creates this schedule.
        var refresh: SignatureRefresh?
        var status: Status?
        var inbox: AlertInbox?
        var startup: StartupMonitor?

        mutating func observeStartup(_ report: StartupReport, rules: IgnoreList, at date: Date, helper: Bool) {
            startup?.observe(report, ignoring: rules, at: date)
            if startup?.event?.date == date {
                inbox?.observe(.startup, active: true, helper: helper, at: date, newOffer: true)
            }
        }
        // Older records had a single shared watermark. Resume those from each opt-in's anchor.
        var watches: [ProtectionCoverage.Target: Watch]?
        var partialIntegrity = false
    }

    // Legacy readers require a top-level mode. Nest it so their decode fails before
    // they can overwrite unrecognized fields. Future incompatible writers must bump revision.
    private struct Envelope: Codable {
        let revision: Int
        let state: Record

        init(_ state: Record) {
            self.state = state
            revision = BackgroundProtection.revision
        }

        init(from decoder: Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            if !values.contains(.revision) && !values.contains(.state) {
                revision = 1
                state = try Record(from: decoder)
                return
            }
            revision = try values.decode(Int.self, forKey: .revision)
            guard (2...BackgroundProtection.revision).contains(revision) else { throw ProtocolError.incompatible }
            state = try values.decode(Record.self, forKey: .state)
        }
    }

    // Keep a wide pool for the latest drop and baseline, then 32 pairs per folder for older drops.
    // Allow an additional bounded launch-job comparison and its last redacted event.
    private static let recordLimit = 2 * 1024 * 1024
    private let home: URL
    private static let appID = "org.diskcove.app"
    private var file: SupportFile { SupportFile(home: home, filename: "BackgroundProtection.json") }

    public init(home: URL = FileManager.default.homeDirectoryForCurrentUser) {
        self.home = home
    }

    private func lock(_ name: String) -> URL {
        home.appending(path: "Library/Application Support/\(Self.appID).\(name).lock")
    }

    // Probe without creating a lock on behalf of the other process. On error yield ownership.
    private func occupied(_ name: String) -> Bool {
        let fd = open(lock(name).path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW_ANY | O_NONBLOCK)
        guard fd >= 0 else { return errno != ENOENT }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_uid == getuid(), info.st_nlink == 1 else { return true }
        return flock(fd, LOCK_SH | LOCK_NB) != 0
    }

    public var isChecking: Bool { occupied("helper") }
    public var mode: Mode { (try? read().record.mode) ?? .off }
    public var status: Status? { try? read().record.status }
    public var signatureRefresh: SignatureRefresh? { try? read().record.refresh }

    func setSignatureRefresh(_ enabled: Bool) throws {
        try update { record, _ in
            if enabled {
                guard record.mode == .enabled else { throw CocoaError(.featureUnsupported) }
                if record.refresh == nil { record.refresh = SignatureRefresh() }
            } else {
                record.refresh = nil
                record.status?.signatureIssue = nil
            }
        }
    }
    public func startupMonitor() throws -> StartupMonitor? { try read().record.startup }

    public func setStartupMonitoring(_ enabled: Bool) throws {
        try update { record, _ in
            if enabled {
                if record.startup == nil { record.startup = StartupMonitor() }
            } else {
                record.startup = nil
            }
        }
    }

    func setStartupAfterQuit(_ enabled: Bool) throws {
        try update { record, _ in
            guard record.startup != nil, !enabled || record.mode == .enabled else { throw CocoaError(.featureUnsupported) }
            record.startup?.afterQuit = enabled
        }
    }

    public func checkStartup(_ startup: StartupItems, since consent: StartupMonitor, ignoring rules: IgnoreList,
                             at now: Date = .now) throws -> StartupMonitor {
        try Task.checkCancellation()
        guard let prior = try startupMonitor(), prior.id == consent.id, prior.date == consent.date,
              now > (prior.date ?? .distantPast), !isChecking else { throw CancellationError() }
        let report = try startup.scan(monitoring: rules)
        try Task.checkCancellation()
        try update { record, _ in
            guard record.startup?.id == consent.id, record.startup?.date == consent.date,
                  !isChecking else { throw CancellationError() }
            record.observeStartup(report, rules: rules, at: now, helper: false)
        }
        guard let current = try startupMonitor(), current.id == consent.id else { throw CancellationError() }
        return current
    }

    public func inbox() throws -> AlertInbox? { try read().record.inbox }

    /// Seal the existing record before the GUI releases ownership to a scheduled helper.
    public func prepareForApp(now: Date = .now) throws {
        let saved = try read()
        func expired(_ date: Date) -> Bool { !(0..<604_800).contains(now.timeIntervalSince(date)) }
        let status = saved.record.status
        guard saved.legacy || status?.oldestLoss.map(expired) == true ||
                (status?.oldestLoss != nil && (status?.date ?? now) > now) ||
                status?.losses?.contains(where: { !$0.retained(at: now) }) == true else { return }
        try update { record, _ in
            record.status?.losses?.removeAll { !$0.retained(at: now) }
            let previous = record.status?.lastComplete
            record.status?.lastComplete = previous?.filter { !expired($0.value) }
            let surveys = record.status?.surveys
            record.status?.surveys = surveys?.compactMapValues { $0.retained(at: now) }
            if record.status?.surveys?.isEmpty == true { record.status?.surveys = nil }
            if let status = record.status, expired(status.date) {
                record.status?.surveys = nil
                record.status?.baseline = nil
                record.status?.resourceBaseline = nil
                record.status?.folderIssues = nil
                record.status?.repeatedGaps = nil
            }
        }
    }

    /// Match names only during an explicit review. Changes to the record invalidate an in-flight lookup.
    public func resourceNames(for id: Date, ignoring rules: IgnoreList) throws -> [String: String] {
        let saved = try read()
        guard let drop = saved.record.status?.diskHistory().first(where: { $0.id == id }),
              let samples = drop.resources else { throw CocoaError(.fileReadUnknown) }
        let rows = drop.managedChanges
        var result = [String: String]()
        for sample in samples where sample.date >= drop.event.low.date {
            let names = try sample.names(home: home, ignoring: rules)
            for row in rows where row.folder == sample.folder { result[row.id] = names[row.token] }
        }
        guard try read().stamp == saved.stamp, drop.retained(at: .now) else { throw CocoaError(.fileReadUnknown) }
        return result
    }

    public func inspectResource(_ row: StorageTimeline.BackgroundDrop.ManagedChange, name: String,
                                for id: Date, ignoring rules: IgnoreList) -> URL? {
        let folder = row.folder
        let base = folder.location(in: home)
        let directory = folder == .worktrees || folder == .runs
        let url = base.appending(path: name, directoryHint: directory ? .isDirectory : .notDirectory)
        guard let saved = try? read(), let root = saved.record.inbox?.folderRoots?[folder],
              saved.record.inbox?.detailedFolders.contains(folder) == true,
              let drop = saved.record.status?.diskHistory().first(where: { $0.id == id }),
              drop.managedChanges.contains(where: { $0.id == row.id && $0.to == row.to }),
              folder.acceptsResource(name), !rules.overlaps(base), let location = directoryInfo(base),
              location.st_uid == getuid(), location.st_dev == directoryInfo(home)?.st_dev,
              TrashRecovery.sameObject(root, location),
              let parent = directoryInfo(url.deletingLastPathComponent()), parent.st_uid == getuid(),
              parent.st_dev == root.device, let info = metadata(url), info.st_uid == getuid(),
              info.st_mode & S_IFMT == (directory ? S_IFDIR : S_IFREG), directory || info.st_nlink == 1,
              info.st_flags & UInt32(SF_DATALESS | UF_HIDDEN) == 0,
              BackgroundResources.key(.init(info)) == row.token,
              directoryInfo(url.deletingLastPathComponent()).map(Stamp.init) == Stamp(parent),
              (try? read().stamp) == saved.stamp else { return nil }
        return url
    }

    public func clearDiskHistory() throws {
        try update { record, _ in
            record.status?.losses = nil
            record.status?.surveys = nil
            record.status?.baseline = nil
            record.status?.resourceBaseline = nil
            record.status?.folderIssues = nil
            record.status?.repeatedGaps = nil
            record.status?.lastComplete = nil
        }
    }

    public func saveInbox(_ value: AlertInbox?, replacing old: AlertInbox?) throws {
        try update { record, _ in
            guard record.inbox == old, value?.valid != false,
                  value?.warnOnDiskLoss != true || old?.warnOnDiskLoss == true || record.mode == .enabled,
                  value?.keepDiskHistory != true || old?.keepDiskHistory == true || record.mode == .enabled,
                  value?.afterQuit != true || old?.afterQuit == true || record.mode == .enabled else {
                throw CocoaError(.fileWriteUnknown)
            }
            if value?.warnOnDiskLoss != true {
                record.status?.disk = nil
                record.status?.uptime = nil
            }
            if value?.keepDiskHistory != true { record.status?.losses = nil }
            if old?.folderRoots != value?.folderRoots || old?.scopeParents != value?.scopeParents {
                let unchanged = (value?.measuredFolders ?? []).filter {
                    old?.folderRoots?[$0] == value?.folderRoots?[$0] &&
                    old?.scopeParents?[$0.monitoringPreset] == value?.scopeParents?[$0.monitoringPreset]
                }
                guard record.mode == .enabled || unchanged == (value?.measuredFolders ?? []) else {
                    throw CocoaError(.fileWriteNoPermission)
                }
                let prior = record.status
                record.status?.surveys = prior?.surveys?.filter { unchanged.contains($0.key) }
                record.status?.baseline = unchanged.isEmpty ? nil : prior?.baseline?.filter { unchanged.contains($0.folder) }
                record.status?.lastComplete = unchanged.isEmpty ? nil : prior?.lastComplete?.filter { unchanged.contains($0.key) }
                record.status?.folderIssues = unchanged.isEmpty ? nil : prior?.folderIssues?.filter { unchanged.contains($0.key) }
                record.status?.repeatedGaps = prior?.repeatedGaps?.intersection(unchanged)
                if record.status?.repeatedGaps?.isEmpty == true { record.status?.repeatedGaps = nil }
                if var drops = record.status?.losses {
                    for i in drops.indices { drops[i].retainFolders(unchanged) }
                    record.status?.losses = drops
                }
            }
            if old?.resourceFolders != value?.resourceFolders || old?.folderRoots != value?.folderRoots {
                let selected = value?.detailedFolders ?? []
                for changed in selected.symmetricDifference(old?.detailedFolders ?? []) {
                    record.status?.surveys?[changed] = nil
                }
                if record.status?.surveys?.isEmpty == true { record.status?.surveys = nil }
                let continuing = selected.filter {
                    old?.detailedFolders.contains($0) == true && old?.folderRoots?[$0] == value?.folderRoots?[$0]
                }
                guard record.mode == .enabled || selected == continuing else { throw CocoaError(.fileWriteNoPermission) }
                record.status?.resourceBaseline?.removeAll { !continuing.contains($0.folder) }
                if record.status?.resourceBaseline?.isEmpty == true { record.status?.resourceBaseline = nil }
                if var drops = record.status?.losses {
                    for i in drops.indices { drops[i].retainDetails(continuing) }
                    record.status?.losses = drops
                }
            }
            record.inbox = value
        }
    }

    private func read() throws -> (record: Record, stamp: Stamp?, legacy: Bool) {
        let saved = try file.read()
        guard let stamp = saved.stamp else { return (Record(), nil, false) }
        guard let data = saved.data, data.count <= Self.recordLimit else { throw CocoaError(.fileReadCorruptFile) }
        let envelope = try JSONDecoder().decode(Envelope.self, from: data)
        let record = envelope.state
        let reviews = record.status?.reviews ?? []
        if envelope.revision < 3 && (record.inbox?.keepDiskHistory == true || record.status?.losses != nil) {
            throw ProtocolError.incompatible
        }
        if envelope.revision < 4 && (record.inbox?.folderRoots != nil || record.status?.baseline != nil) {
            throw ProtocolError.incompatible
        }
        if envelope.revision < 6 && (record.inbox?.resourceFolders != nil || record.status?.resourceBaseline != nil ||
            record.status?.losses?.contains(where: { $0.resources != nil }) == true) {
            throw ProtocolError.incompatible
        }
        if envelope.revision < 7 && (record.refresh != nil || record.status?.signatureIssue != nil) {
            throw ProtocolError.incompatible
        }
        if envelope.revision < 8 && (record.startup != nil || record.inbox?.entries.contains { $0.kind == .startup } == true) {
            throw ProtocolError.incompatible
        }
        if envelope.revision < 9 && (record.inbox?.scopeParents != nil || record.status?.repeatedGaps != nil) {
            throw ProtocolError.incompatible
        }
        if let status = record.status, let surveys = status.surveys {
            guard envelope.revision >= 10 else { throw ProtocolError.incompatible }
            guard record.mode == .enabled, let inbox = record.inbox, inbox.keepDiskHistory,
                  !surveys.isEmpty, surveys.count <= AlertInbox.folderLimit,
                  surveys.allSatisfy({ folder, survey in
                      guard let root = inbox.folderRoots?[folder] else { return false }
                      return survey.valid(at: status.date, root: root)
                  }) else { throw CocoaError(.fileReadCorruptFile) }
        }
        if let gaps = record.status?.repeatedGaps {
            guard !gaps.isEmpty, gaps.allSatisfy({ key in
                [.movies, .downloads].contains(key.monitoringPreset) && record.status?.folderIssues?[key]?.canNarrow == true
            }) else { throw CocoaError(.fileReadCorruptFile) }
        }
        if record.startup?.valid == false || (record.startup?.afterQuit == true && record.mode == .off) {
            throw CocoaError(.fileReadCorruptFile)
        }
        if record.refresh != nil && record.mode == .off { throw CocoaError(.fileReadCorruptFile) }
        if let status = record.status, let details = status.resourceBaseline {
            guard !details.isEmpty, record.inbox?.acceptsDetails(details, at: status.date) == true
            else { throw CocoaError(.fileReadCorruptFile) }
        }
        if let status = record.status, status.folderIssues != nil || status.lastComplete != nil {
            guard envelope.revision >= 5, let inbox = record.inbox, inbox.keepDiskHistory,
                  status.folderIssues?.keys.allSatisfy({ inbox.measuredFolders.contains($0) && !status.measuredFolders.contains($0) }) != false,
                  status.lastComplete?.allSatisfy({ inbox.measuredFolders.contains($0.key) && $0.value <= status.date }) != false
            else { throw CocoaError(.fileReadCorruptFile) }
        }
        if let status = record.status, let baseline = status.baseline {
            guard record.inbox?.keepDiskHistory == true, record.inbox?.accepts(baseline, at: status.date) == true
            else { throw CocoaError(.fileReadCorruptFile) }
        }
        if let drops = record.status?.losses {
            guard record.inbox?.keepDiskHistory == true, drops.count <= 32, drops.allSatisfy(\.valid),
                  drops.allSatisfy({ $0.validEvidence(for: record.inbox) }),
                  zip(drops, drops.dropFirst()).allSatisfy({ $0.id >= $1.event.last.date && $1.event.status != .active })
            else { throw CocoaError(.fileReadCorruptFile) }
        }
        guard record.inbox?.valid != false, reviews.count <= 12, Set(reviews.map(\.id)).count == reviews.count,
              Set(reviews.map(\.target)).count == reviews.count,
              reviews.allSatisfy({ (1...100_000).contains($0.count) && $0.scope.count == 32 && $0.target != .integrity })
        else { throw CocoaError(.fileReadCorruptFile) }
        return (record, stamp, envelope.revision < Self.revision)
    }

    // The short writer lock serializes control changes with checkpoint replacement. A pass
    // that lost its original stamp can never re-enable itself or undo an acknowledgement.
    @discardableResult
    private func update(_ edit: (inout Record, Stamp?) throws -> Void) throws -> Stamp {
        guard let writer = try InstanceLock(at: lock("helper-state")) else { throw CocoaError(.fileLocking) }
        defer { withExtendedLifetime(writer) {} }
        var saved = try read()
        try edit(&saved.record, saved.stamp)
        let data = try JSONEncoder().encode(Envelope(saved.record))
        guard data.count <= Self.recordLimit else { throw CocoaError(.fileWriteOutOfSpace) }
        return try file.write(data, replacing: saved.stamp)
    }

    public func setMode(_ mode: Mode) throws {
        try update { record, _ in
            record.mode = mode
            if mode != .enabled {
                record.status?.surveys = nil
                record.status?.disk = nil
                record.status?.uptime = nil
                record.status?.baseline = nil
                record.status?.resourceBaseline = nil
                record.status?.writerRevision = nil
                if record.status?.losses != nil, var drops = record.status?.diskHistory() {
                    StorageTimeline.BackgroundDrop.interrupt(&drops)
                    record.status?.losses = drops
                }
            }
            if mode == .off {
                let old = record.status
                record = Record(inbox: record.inbox, startup: record.startup)
                record.startup?.afterQuit = false
                record.inbox?.afterQuit = false
                record.inbox?.warnOnDiskLoss = false
                record.inbox?.deliveryFailed = false
                if let old, old.flagged > 0 || old.integrityChanges > 0 {
                    record.status = Status(date: old.date, keepingAlertsFrom: old)
                }
            }
        }
    }

    public func clearCoverage() throws {
        guard try read().record.status?.coverage != nil else { return }
        try update { record, _ in record.status?.coverage = nil }
    }

    public func discardCheckpoint(_ target: ProtectionCoverage.Target) throws {
        guard try read().record.watches?[target] != nil else { return }
        try update { record, _ in record.watches?[target] = nil }
    }

    public func acknowledge() throws {
        try update { record, _ in
            let acknowledged = record.status?.reviews.map { value in
                var alert = value
                if alert.outstanding { alert.state = .acknowledged }
                return alert
            }
            record.status?.alerts = acknowledged
            record.status?.unassigned = false
            record.status?.flagged = 0
            record.status?.lastFlaggedAt = nil
            record.status?.integrityChanges = 0
            record.status?.lastIntegrityChange = nil
            if record.mode == .off { record.status = nil }
        }
    }

    // Only user-requested all-date checks can resolve an alert. Periodic checks are incremental.
    public func review(_ alert: Alert, report: MalwareReport, scanner: MalwareScanner,
                       ignoring rules: IgnoreList, enabled: Set<ProtectionCoverage.Target>) throws {
        let target = alert.target
        guard enabled.contains(target), scanner.home.path == home.path, ProtectionCoverage.Target(report.scope) == target,
              alert.state != .resolved, (report.scanStarted ?? report.date) >= alert.date, !report.engineWarning else { return }
        switch report.scope {
        case .quick: break
        case .applications(let since), .downloads(let since, _): guard since == .distantPast else { return }
        case .watched(let folder, let since):
            guard since == .distantPast, folder.valid(home: home, ignoring: rules) else { return }
        case .custom, .full: return
        }
        let found = !report.findings.isEmpty || report.priorAlerts > 0
        guard found || (ProtectionCoverage.Outcome(report).isComplete && report.checked + report.priorChecked > 0 &&
                        alert.scope == Alert.fingerprint(target, scanner: scanner, rules: rules)) else { return }
        try update { record, _ in
            guard var status = record.status, let index = status.reviews.firstIndex(of: alert) else {
                throw CocoaError(.fileReadUnknown)
            }
            status.alerts?[index].state = found ? .confirmed : .resolved
            if found {
                status.flagged = max(status.flagged, alert.count)
                status.lastFlaggedAt = max(status.lastFlaggedAt ?? .distantPast, alert.date)
            } else if !status.hasUnassignedAlerts {
                let pending = status.reviews.filter(\.outstanding)
                status.flagged = pending.reduce(0) { $0 + $1.count }
                status.lastFlaggedAt = pending.map(\.date).max()
            }
            record.status = status
        }
    }

    public func run(approved: @escaping @Sendable () -> Bool = { false }) async throws {
        guard mode == .enabled, !occupied("instance") else { return }
        let deadline = ContinuousClock.now + .seconds(600)
        let work = Task.detached(priority: .background) {
            let settings = UserDefaults.standard.persistentDomain(forName: Self.appID) ?? [:]
            var keys: Set<URLResourceKey> = [.volumeAvailableCapacityKey]
            if try inbox()?.warnOnDiskLoss == true { keys.formUnion([.volumeTotalCapacityKey, .volumeUUIDStringKey]) }
            let volume = try? home.resourceValues(forKeys: keys)
            try check(preferences: settings, now: .now, freeBytes: volume?.volumeAvailableCapacity.map { Int64($0) },
                      volume: volume?.volumeUUIDString.flatMap(UUID.init(uuidString:)),
                      totalBytes: volume?.volumeTotalCapacity.map { Int64($0) },
                      uptime: Double(clock_gettime_nsec_np(CLOCK_UPTIME_RAW)) / 1e9,
                      thermal: ProcessInfo.processInfo.thermalState, scanner: MalwareScanner(home: home),
                      approved: approved, startup: StartupItems()) { history, rules in
                try history.refreshing(applications: Applications(), startup: StartupItems(), verifier: AppIntegrity(),
                                       ignoring: rules, changes: MalwareChanges(), full: true)
            }
        }
        let watchdog = Task.detached(priority: .background) {
            while !Task.isCancelled {
                try await Task.sleep(for: .milliseconds(500))
                if ContinuousClock.now >= deadline || occupied("instance") || mode != .enabled {
                    work.cancel()
                    return
                }
            }
        }
        defer { watchdog.cancel() }
        try await withTaskCancellationHandler { try await work.value } onCancel: { work.cancel() }
    }

    /// Deliver one generic notification for this pass. Re-read consent after waiting for macOS.
    @MainActor
    public func deliverAlerts(since start: Date, preferences: () -> [String: Any],
                              authorized: () async -> Bool, send: () async throws -> Void) async throws {
        func allowed() -> Bool {
            let settings = preferences()
            return settings["healthNotifications"] as? Bool == true &&
                (settings["healthPausedUntil"] as? Date ?? .distantPast) <= .now &&
                !Task.isCancelled && !occupied("instance")
        }
        guard allowed(), let owner = try InstanceLock(at: lock("helper")) else { return }
        defer { withExtendedLifetime(owner) {} }
        let (record, stamp, _) = try read()
        guard record.mode == .enabled, let status = record.status, status.date >= start,
              (0...900).contains(Date.now.timeIntervalSince(status.date)),
              var inbox = record.inbox, inbox.afterQuit else { return }
        let pending = AlertInbox.Kind.allCases.filter { kind in
            guard inbox.due(kind) else { return false }
            switch kind {
            case .storage: return status.lowSpace
            case .backgroundLoss: return inbox.warnOnDiskLoss && status.disk?.warning == true
            case .thermal: return status.thermalWarning
            case .malware: return status.flagged > 0
            case .integrity: return status.integrityChanges > 0
            case .startup:
                guard let startup = record.startup, startup.afterQuit, startup.date == status.date,
                      let event = startup.event else { return false }
                return inbox.entries.contains { $0.kind == .startup && $0.fromHelper && $0.date == event.date }
            case .coverage: return status.needsCoverageReview
            case .updates, .rapidStorage, .growth, .cpu, .memory, .appLoad, .unresponsive: return false
            }
        }
        guard !pending.isEmpty else { return }
        let permission = await authorized()
        guard allowed(), try read().stamp == stamp else { return }
        inbox.deliveryFailed = true
        if permission {
            do {
                try await send()
                inbox.sent(pending)
                inbox.deliveryFailed = false
            } catch is CancellationError { throw CancellationError() }
            catch { /* Persist a redacted delivery warning for the next open. */ }
        }
        try saveInbox(inbox, replacing: record.inbox)
    }

    func check(preferences: [String: Any], now: Date, freeBytes: Int64?, volume: UUID? = nil,
               totalBytes: Int64? = nil, uptime: TimeInterval? = nil, thermal: ProcessInfo.ThermalState,
               scanner: MalwareScanner, approved: () -> Bool = { false }, startup: StartupItems? = nil,
               folderEntryLimit: Int = 50_000,
               inspect: (IntegrityHistory, IgnoreList) throws -> IntegrityHistory) throws {
        let started = Date.now
        guard mode == .enabled, !occupied("instance"), let owner = try InstanceLock(at: lock("helper")) else { return }
        defer { withExtendedLifetime(owner) {} }
        var (record, stamp, _) = try read()
        guard record.mode == .enabled else { return }
        let previous = record.status
        var result = Status(date: now, keepingAlertsFrom: previous)
        result.writerRevision = Self.revision
        result.coverage = previous?.coverage ?? ProtectionCoverage()
        let monitorIntegrity = preferences["monitorIntegrity"] as? Bool == true
        let cadence = Cadence(rawValue: preferences["malwareCadence"] as? String ?? "") ?? .off
        if monitorIntegrity {
            result.lastIntegrityCheck = previous?.lastIntegrityCheck
            result.integrityChecked = previous?.integrityChecked
        }
        if cadence != .off { result.lastQuickScan = previous?.lastQuickScan }

        func mayContinue() throws {
            try Task.checkCancellation()
            guard !occupied("instance"), try read().stamp == stamp else { throw CancellationError() }
        }
        func save(finished: Bool = false) throws {
            var progress = result
            if !finished { progress.incomplete = true }
            if finished { record.inbox?.observe(progress) }
            record.status = progress
            stamp = try update { saved, current in
                guard current == stamp else { throw CancellationError() }
                saved = record
            }
        }

        try mayContinue()
        var health = HealthWatch()
        let reserve = StorageReserve(preferences: preferences)
        let free = freeBytes.flatMap { $0 >= 0 ? $0 : nil }
        health.sample(at: now, freeBytes: free, reserve: reserve,
                      cpu: nil, thermal: thermal, memoryWarning: false)
        result.freeBytes = free
        result.lowSpace = health.active[.storage] != nil
        result.thermalWarning = health.active[.thermal] != nil
        result.incomplete = free == nil
        if record.inbox?.warnOnDiskLoss == true {
            // A nominal 15-minute interval can include sleep or a wall-clock correction.
            result.uptime = uptime
            let continuous = uptime.map { current in
                guard let previous, let prior = previous.uptime else { return false }
                return prior < current && abs(current - prior - now.timeIntervalSince(previous.date)) < 30
            } ?? true
            result.disk = DiskComparison(volume: volume, total: totalBytes, free: free, reserve: reserve,
                                         date: now, previous: continuous ? previous : nil)
            if result.disk == nil { result.incomplete = true }
            if record.inbox?.keepDiskHistory == true {
                var drops = previous?.diskHistory(at: now) ?? []
                if let previous, previous.losses != nil {
                    StorageTimeline.BackgroundDrop.record(&drops,
                        before: .init(available: previous.freeBytes, total: totalBytes, date: previous.date),
                        latest: .init(available: free, total: totalBytes, date: now),
                        disk: result.disk, reserve: reserve, previousWarning: previous.disk?.warning == true)
                    if drops.first?.warningDate == now, drops.first?.event.start.date == previous.date {
                        drops[0].captureStart(record.inbox?.measuredFolders ?? [], before: previous.baseline ?? [],
                                              issues: previous.folderIssues, details: previous.resourceBaseline)
                    }
                }
                result.losses = drops
                if let folders = record.inbox?.measuredFolders, !folders.isEmpty {
                    // Keep the last committed cursor if the helper stops partway through this check.
                    if let previous, previous.date < now, let disk = result.disk,
                       disk.fingerprint == previous.disk?.fingerprint, let surveys = previous.surveys {
                        let retained = surveys.compactMapValues { $0.retained(at: now) }
                        result.surveys = retained.isEmpty ? nil : retained
                    }
                    let issue: SpaceInventory.CoverageIssue = result.disk == nil ? .volume : .interrupted
                    let pendingIssues = Dictionary(uniqueKeysWithValues: folders.map { ($0, issue) })
                    result.folderIssues = pendingIssues
                    result.lastComplete = [:]
                    for folder in folders { result.lastComplete?[folder] = previous?.lastMeasurement(folder, at: now) }
                    if result.losses?.first?.event.low.date == now {
                        result.losses?[0].captureLow([], issues: pendingIssues)
                    }
                }
                // Commit the completed disk reading and its alert together even
                // if a later, independent protection scan is interrupted.
                record.inbox?.observeDiskLoss(result)
            }
        }
        try save()

        guard let paths = (preferences["ignoredPaths"] ?? [String]()) as? [String],
              paths.allSatisfy({ $0.hasPrefix("/") && !$0.contains("\0") }) else { return }
        let rules = IgnoreList(paths: paths)
        guard rules.urls.count == paths.count else { return }
        if let monitor = record.startup, monitor.afterQuit {
            try mayContinue()
            if let startup, now > (monitor.date ?? .distantPast), approved() {
                let report = try startup.scan(monitoring: rules)
                try mayContinue()
                guard approved() else { throw CancellationError() }
                record.observeStartup(report, rules: rules, at: now, helper: true)
                try save()
            } else {
                result.incomplete = true
            }
        }
        if let inbox = record.inbox, !inbox.measuredFolders.isEmpty, result.disk != nil {
            var readings = [StorageTrend.Measurement]()
            var details = [BackgroundResources]()
            let digest = Data(SHA256.hash(data: Data(rules.paths.joined(separator: "\0").utf8)))
            for preset in TrackedFolder.presets {
                guard let folder = inbox.measurement(in: preset) else { continue }
                try mayContinue()
                let pass = FolderSurvey.Pass(result.surveys?[folder], rules: digest, now: now)
                result.surveys?[folder] = nil
                var detail: BackgroundResources?
                do {
                    if folder != preset && !approved() { throw SpaceInventory.CoverageIssue.approval }
                    let total = try inbox.sampleFolder(folder, home: home, ignoring: rules, sample: now, started: started,
                                                       entryLimit: folderEntryLimit, pass: pass) { detail = $0 }
                    if folder != preset && !approved() { throw SpaceInventory.CoverageIssue.approval }
                    readings.append(total)
                    result.folderIssues?[folder] = nil
                    result.lastComplete?[folder] = now
                } catch let issue as SpaceInventory.CoverageIssue {
                    if folder != preset && (issue == .approval || !approved()) {
                        result.folderIssues?[folder] = .approval
                        continue
                    }
                    result.folderIssues?[folder] = issue
                    if issue == .multiPass || ((issue == .entryLimit || issue == .timeLimit) && pass.survey.batch != nil) {
                        if result.surveys == nil { result.surveys = [:] }
                        result.surveys?[folder] = pass.survey
                    }
                    if !pass.advanced, (preset == .downloads || preset == .movies), issue.canNarrow,
                       let previous, previous.folderIssues?[folder]?.canNarrow == true,
                       previous.date < now, now.timeIntervalSince(previous.date) < 604_800 {
                        if result.repeatedGaps == nil { result.repeatedGaps = [] }
                        result.repeatedGaps?.insert(folder)
                    }
                }
                if let detail { details.append(detail) }
            }
            if result.surveys?.isEmpty == true { result.surveys = nil }
            result.baseline = readings
            result.resourceBaseline = details.isEmpty ? nil : details
            if readings.count != inbox.measuredFolders.count { result.incomplete = true }
            if result.disk?.warning != nil, result.losses?.first?.event.low.date == now {
                let issues = result.folderIssues
                result.losses?[0].captureLow(readings, issues: issues, details: details)
            }
            try mayContinue()
            try save()
        }
        if monitorIntegrity {
            try mayContinue()
            let elapsed = now.timeIntervalSince(previous?.lastIntegrityCheck ?? .distantPast)
            if !(0..<86_400).contains(elapsed) {
                result.coverage?.record(.integrity, .interrupted, at: now)
                try save()
                do {
                    let baseline: IntegrityHistory
                    if let raw = preferences["integrityHistory"] {
                        guard let data = raw as? Data else { throw CocoaError(.fileReadCorruptFile) }
                        baseline = try IntegrityHistory.load(data)
                    } else { baseline = IntegrityHistory() }
                    let refreshed = try inspect(baseline, rules)
                    let known = Set(baseline.notices.map(\.id))
                    let changes = refreshed.notices.filter { !known.contains($0.id) }.count
                    if changes > 0 {
                        result.integrityChanges = changes
                        result.lastIntegrityChange = now
                    }
                    result.integrityChecked = refreshed.checked
                    result.lastIntegrityCheck = now
                    record.partialIntegrity = baseline.date == nil || refreshed.unavailable > 0 || refreshed.incompleteHelpers
                    result.coverage?.record(.integrity, record.partialIntegrity ? .comparison : .complete,
                                            checked: refreshed.checked, alerts: changes, at: now)
                } catch is CancellationError { throw CancellationError() }
                catch {
                    record.partialIntegrity = true
                    result.coverage?.record(.integrity, .failed, at: now)
                }
                try save()
            }
            if record.partialIntegrity { result.incomplete = true }
        }

        try mayContinue()
        record.watches = record.watches?.filter { target, watch in
            watch.fingerprint == nil || watch.fingerprint == Alert.fingerprint(target, scanner: scanner, rules: rules)
        }
        let watches = scopes(preferences: preferences, rules: rules, now: now, progress: record.watches ?? [:])
        let active = Set(watches.scopes.compactMap { ProtectionCoverage.Target($0) })
        record.watches = (record.watches ?? [:]).filter { active.contains($0.key) }
        result.watchCount = watches.scopes.count
        if watches.incomplete { result.incomplete = true }
        for (target, reason) in watches.skipped { result.coverage?.record(target, reason, at: now) }
        var quickDue = false
        if cadence != .off {
            if let anchor = preferences["malwareAnchor"] as? Date, anchor <= now {
                let last = result.lastQuickScan.flatMap { $0 <= now ? $0 : nil }
                quickDue = cadence.due(since: max(anchor, last ?? .distantPast), now: now)
            } else {
                result.incomplete = true
                result.coverage?.record(.quick, .clock, at: now)
            }
        }
        let scheduled = cadence != .off && (preferences["malwareAnchor"] as? Date ?? .distantFuture) <= now
        if scheduled || !watches.scopes.isEmpty {
            if var refresh = record.refresh {
                if let data = preferences["signatureRefresh"] as? Data, data.count <= 4096 {
                    refresh.merge(try? JSONDecoder().decode(SignatureRefresh.self, from: data))
                }
                if (refresh.lastAttempt ?? .distantPast) > now {
                    result.signatureIssue = .clock
                } else if !scanner.installed || !scanner.canUpdate {
                    result.signatureIssue = .missingTools
                } else if !approved() {
                    result.signatureIssue = .approval
                } else if refresh.next(ready: scanner.ready, now: now) <= now {
                    try mayContinue()
                    // Reserve a retry interval before starting the updater, including across a crash.
                    refresh.finished(success: false, at: now)
                    record.refresh = refresh
                    result.signatureIssue = .interrupted
                    try save()
                    do {
                        try scanner.update {
                            try mayContinue()
                            guard approved() else { throw CocoaError(.featureUnsupported) }
                        }
                        try mayContinue()
                        refresh.finished(success: true, at: now)
                        result.signatureIssue = nil
                    } catch is CancellationError { throw CancellationError() }
                    catch { result.signatureIssue = approved() ? .failed : .approval }
                } else if refresh.retryAfter != nil {
                    result.signatureIssue = previous?.signatureIssue == .interrupted ? .interrupted : .failed
                }
                record.refresh = refresh
            }
            if result.signatureIssue == nil {
                if !scanner.ready { result.signatureIssue = .unavailable }
                else if let date = scanner.definitionDate, now.timeIntervalSince(date) >= 6 * 86_400 {
                    result.signatureIssue = .expiring
                }
            }
            try mayContinue()
            try save()
        }
        var findings = Set<URL>()
        var coveredDownloads = false
        let recent = previous?.coverage?.entries(at: now) ?? []
        func priority(_ scope: MalwareScope) -> Int {
            guard let target = ProtectionCoverage.Target(scope) else { return 4 }
            return ProtectionCoverage.priority(recent.first { $0.target == target }, gap: false, changes: false,
                                               continuing: record.watches?[target]?.batch != nil)
        }
        let ordered = watches.scopes.sorted { priority($0) < priority($1) }
        for scope in (quickDue ? [MalwareScope.quick] : []) + ordered {
            // A complete Quick Scan already included Downloads. If it was partial,
            // retain the narrower check and count a repeated detection only once.
            guard let target = ProtectionCoverage.Target(scope) else { continue }
            if coveredDownloads, target == .downloads {
                result.coverage?.record(target, .viaQuick, at: now)
                record.watches?[target] = Watch(through: now, fingerprint: Alert.fingerprint(target, scanner: scanner, rules: rules))
                continue
            }
            try mayContinue()
            if let issue = ProtectionCoverage.Outcome.engineIssue(installed: scanner.installed, signatures: scanner.signatures) {
                result.engineUnavailable = true
                result.incomplete = true
                result.coverage?.record(target, issue, at: now)
                continue
            }
            result.coverage?.record(target, .interrupted, at: now)
            try save()
            do {
                let previous = record.watches?[target]
                let fingerprint = Alert.fingerprint(target, scanner: scanner, rules: rules)
                let report = try scanner.scan(scope, ignoring: rules, resuming: previous?.batch, started: now)
                try mayContinue()
                result.coverage?.record(target, report: report, at: now)
                result.checkedFiles += report.checked
                findings.formUnion(report.findings.map(\.id))
                if !report.findings.isEmpty {
                    result.note(target, count: report.findings.count, scope: fingerprint)
                    result.flagged = findings.count
                    result.lastFlaggedAt = now
                }
                if report.partial { result.incomplete = true }
                if case .quick = scope {
                    coveredDownloads = !report.partial
                    if !report.needsRetry { result.lastQuickScan = now }
                } else {
                    record.watches?[target] = (previous ?? Watch()).advanced(report, started: now, fingerprint: fingerprint)
                }
            } catch is CancellationError { throw CancellationError() }
            catch {
                result.coverage?.record(target, .failed, at: now)
                result.incomplete = true
            }
            try save()
        }
        try mayContinue()
        try save(finished: true)
    }

    private struct FolderCheck: Decodable {
        let folder: WatchedFolder
        let since: Date
    }

    private func scopes(preferences: [String: Any], rules: IgnoreList, now: Date,
                        progress: [ProtectionCoverage.Target: Watch]) -> (scopes: [MalwareScope], incomplete: Bool,
                                            skipped: [(ProtectionCoverage.Target, ProtectionCoverage.Outcome)]) {
        var scopes = [MalwareScope]()
        var skipped = [(ProtectionCoverage.Target, ProtectionCoverage.Outcome)]()
        var incomplete = false
        func since(_ target: ProtectionCoverage.Target, _ anchor: Date) -> Date {
            guard let last = progress[target]?.through, last <= now else { return anchor }
            return max(last, anchor)
        }
        if preferences["malwareDownloads"] as? Bool == true {
            let nested = preferences["malwareNestedDownloads"] as? Bool == true
            let target: ProtectionCoverage.Target = nested ? .nestedDownloads : .downloads
            if rules.contains(home.appending(path: "Downloads")) { skipped.append((target, .ignored)) }
            else if let anchor = preferences["downloadsAnchor"] as? Date, anchor <= now {
                scopes.append(.downloads(since: since(target, anchor), recursive: nested))
            } else { skipped.append((target, .clock)) }
        }
        if preferences["malwareApps"] as? Bool == true {
            if let anchor = preferences["appsAnchor"] as? Date, anchor <= now {
                scopes.append(.applications(since: since(.applications, anchor)))
            } else { skipped.append((.applications, .clock)) }
        }
        if let raw = preferences["malwareFolders"] {
            if let data = raw as? Data, data.count <= 65_536,
               let folders = try? JSONDecoder().decode([FolderCheck].self, from: data), folders.count <= 5 {
                var registered = IgnoreList()
                for location in folders {
                    let folder = location.folder
                    guard location.since <= now, !registered.overlaps(folder.url),
                          folder.valid(home: home, ignoring: rules) else {
                        skipped.append((folder.target, location.since > now ? .clock : .invalidFolder))
                        continue
                    }
                    registered.insert(folder.url)
                    scopes.append(.watched(folder, since: since(folder.target, location.since)))
                }
            } else { incomplete = true }
        }
        return (scopes, incomplete || !skipped.isEmpty, skipped)
    }
}
