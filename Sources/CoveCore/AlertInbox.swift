import Darwin
import Foundation

/// One redacted summary per category. The original findings and their review state
/// remain in their own stores, independent of snoozing or clearing the inbox.
public struct AlertInbox: Codable, Sendable, Equatable {
    public enum Kind: String, CaseIterable, Codable, Sendable {
        case malware, storage, thermal, integrity, startup, coverage, updates, backgroundLoss
        case rapidStorage, growth, cpu, memory, appLoad, unresponsive

        public init(_ signal: HealthSignal) {
            switch signal {
            case .storage: self = .storage
            case .thermal: self = .thermal
            case .cpu: self = .cpu
            case .memory: self = .memory
            }
        }

        public init(_ issue: PerformanceIncidents.Incident) {
            self = issue.reason == .timeout ? .unresponsive : .appLoad
        }

        public var signal: MacHealth.Signal? {
            switch self {
            case .cpu: .cpu
            case .memory: .memory
            case .thermal: .thermal
            case .storage: .storage
            default: nil
            }
        }

        fileprivate var liveOnly: Bool {
            switch self {
            case .rapidStorage, .growth, .cpu, .memory, .appLoad, .unresponsive: true
            case .malware, .storage, .thermal, .integrity, .startup, .coverage, .updates, .backgroundLoss: false
            }
        }
    }

    public struct Entry: Identifiable, Codable, Sendable, Equatable {
        public var id: Kind { kind }
        public let kind: Kind
        public let date: Date
        public let fromHelper: Bool
        public fileprivate(set) var urgentAt: Date?
        public fileprivate(set) var endedAt: Date?
        fileprivate var changed: Date { endedAt ?? urgentAt ?? date }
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
    // Omitted in legacy inboxes. Enabling this never enables notification delivery.
    private var diskLoss: Bool?
    public var warnOnDiskLoss: Bool {
        get { diskLoss == true }
        set {
            diskLoss = newValue ? true : nil
            if !newValue { keepDiskHistory = false }
        }
    }
    private var diskHistory: Bool?
    public var keepDiskHistory: Bool {
        get { diskHistory == true }
        set {
            diskHistory = newValue ? true : nil
            if !newValue { folderRoots = nil; resourceFolders = nil }
        }
    }
    // Consent is per preset and original directory. Never persist a custom path here.
    public static let folderLimit = 3
    private(set) var folderRoots: [TrackedFolder: Stamp]?
    public var measuredFolders: Set<TrackedFolder> { Set((folderRoots ?? [:]).keys) }

    private(set) var resourceFolders: Set<TrackedFolder>?
    public var detailedFolders: Set<TrackedFolder> { resourceFolders ?? [] }

    public mutating func setResourceTracking(_ folder: TrackedFolder, enabled: Bool) throws {
        if enabled {
            guard folder.managed, measuredFolders.contains(folder) else { throw CocoaError(.featureUnsupported) }
            resourceFolders = detailedFolders.union([folder])
        } else {
            resourceFolders?.remove(folder)
            if resourceFolders?.isEmpty == true { resourceFolders = nil }
        }
    }

    public mutating func setMeasurement(_ folder: TrackedFolder, enabled: Bool,
                                        home: URL, ignoring rules: IgnoreList) throws {
        if !enabled {
            try setResourceTracking(folder, enabled: false)
            folderRoots?[folder] = nil
            if folderRoots?.isEmpty == true { folderRoots = nil }
            return
        }
        guard keepDiskHistory, warnOnDiskLoss, TrackedFolder.presets.contains(folder),
              measuredFolders.count < Self.folderLimit, !folder.overlaps(measuredFolders, home: home)
        else { throw CocoaError(.featureUnsupported) }
        let url = folder.location(in: home)
        guard !rules.overlaps(url), let root = directoryInfo(url), root.st_uid == getuid(),
              root.st_dev == directoryInfo(home)?.st_dev, root.st_flags & UInt32(SF_DATALESS) == 0
        else { throw CocoaError(.fileReadNoPermission) }
        if folderRoots == nil { folderRoots = [:] }
        folderRoots?[folder] = Stamp(root)
    }

    func acceptsDetails(_ readings: [BackgroundResources], at date: Date) -> Bool {
        readings.count <= Self.folderLimit && Set(readings.map(\.folder)).count == readings.count &&
            readings.allSatisfy { $0.valid(for: self, at: date) }
    }

    func accepts(_ readings: [StorageTrend.Measurement], at date: Date) -> Bool {
        Set(readings.map(\.folder)).count == readings.count && readings.allSatisfy { reading in
            guard let started = reading.started else { return false }
            return reading.resources == nil && reading.bytes >= 0 && folderRoots?[reading.folder] == reading.root &&
                started >= date && started <= reading.date && reading.date <= date + 20
        }
    }

    /// A user-requested test uses the same limits and any active pin, without writing consent or a baseline.
    public func testCoverage(_ folder: TrackedFolder, home: URL, ignoring rules: IgnoreList,
                             subfolder: URL? = nil) throws -> Int64 {
        try sampleFolder(folder, home: home, ignoring: rules, sample: .now, started: .now,
                         preflight: true, subfolder: subfolder).bytes
    }

    func sampleFolder(_ folder: TrackedFolder, home: URL, ignoring rules: IgnoreList, sample: Date,
                      started: Date, preflight: Bool = false, subfolder: URL? = nil, entryLimit: Int = 50_000,
                      budget: Duration = .seconds(4),
                      detail: ((BackgroundResources) -> Void)? = nil) throws -> StorageTrend.Measurement {
        typealias Issue = SpaceInventory.CoverageIssue
        try Task.checkCancellation()
        let pinned = folderRoots?[folder]
        guard TrackedFolder.presets.contains(folder), preflight || (keepDiskHistory && pinned != nil)
        else { throw Issue.excluded }
        let preset = folder.location(in: home)
        let url = subfolder ?? preset
        guard !rules.overlaps(url), !folder.overlaps(measuredFolders.subtracting([folder]), home: home)
        else { throw Issue.excluded }
        let began = Date.now
        guard (0...20).contains(began.timeIntervalSince(started)) else { throw Issue.unaligned }
        let deadline = ContinuousClock.now + budget
        guard let parent = directoryInfo(preset) else { throw errno == ENOENT ? Issue.missing : Issue.inaccessible }
        if let pinned, !TrashRecovery.sameObject(pinned, parent) { throw Issue.replaced }
        let target: TrackedFolder
        if subfolder != nil {
            guard preflight, folder == .downloads || folder == .movies,
                  url.pathComponents.starts(with: preset.pathComponents), url.pathComponents.count > preset.pathComponents.count,
                  let child = TrackedFolder(folder: url, home: home, ignoring: rules) else { throw Issue.excluded }
            target = child
        } else { target = folder }
        guard let root = directoryInfo(url), directoryInfo(preset).map(Stamp.init) == Stamp(parent) else { throw Issue.changed }
        guard root.st_uid == getuid(), root.st_dev == directoryInfo(home)?.st_dev,
              root.st_flags & UInt32(SF_DATALESS) == 0 else { throw Issue.unsupported }
        let limit = SpaceInventory.AggregateLimit(root: Stamp(root), entries: entryLimit, deadline: deadline)
        let inventory: SpaceInventory
        let tracking = !preflight && detail != nil && detailedFolders.contains(folder) ? folder : nil
        func record(_ resources: EnvironmentSnapshot?, partial: Bool, end: Date) throws {
            guard let tracking, let resources, let detail else { return }
            try Task.checkCancellation()
            guard began <= end, end.timeIntervalSince(started) <= 20 else { throw Issue.unaligned }
            guard directoryInfo(url).map(Stamp.init) == limit.root else { throw Issue.changed }
            detail(BackgroundResources(tracking, root: pinned ?? limit.root, snapshot: resources,
                                       date: sample + end.timeIntervalSince(started), partial: partial))
        }
        do {
            inventory = try SpaceInventory(url, home: home, rules: rules, aggregate: limit, tracking: tracking) { _, _ in }
        } catch let failure as SpaceInventory.PartialAggregate {
            try record(failure.resources, partial: true, end: .now)
            throw failure.issue
        } catch SpaceInventory.Failure.changed { throw Issue.changed }
        catch is SpaceInventory.Failure { throw Issue.inaccessible }
        try Task.checkCancellation()
        let end = Date.now
        guard directoryInfo(url).map(Stamp.init) == limit.root, directoryInfo(preset).map(Stamp.init) == Stamp(parent)
        else { throw Issue.changed }
        let expired = ContinuousClock.now > deadline
        try record(inventory.resources, partial: expired || inventory.protected > 0 || inventory.skipped > 0 ||
                    inventory.ignored > 0, end: end)
        guard inventory.ignored == 0 else { throw Issue.excluded }
        guard inventory.protected == 0 else { throw Issue.unsupported }
        guard inventory.skipped == 0 else { throw Issue.inaccessible }
        guard !expired else { throw Issue.timeLimit }
        guard began <= end, end.timeIntervalSince(started) <= 20 else { throw Issue.unaligned }
        return StorageTrend.Measurement(folder: target, date: sample + end.timeIntervalSince(started),
                                        bytes: inventory.measured, root: preflight ? limit.root : pinned ?? limit.root,
                                        started: sample + began.timeIntervalSince(started))
    }

    // Keep the legacy layout when reading summaries during migration.
    private enum CodingKeys: String, CodingKey {
        case afterQuit, deliveryFailed, helperEntries = "entries", updateEntry, liveEntries, diskLoss, diskHistory
        case folderRoots, resourceFolders
    }
    private var helperEntries = [Entry]()
    private var updateEntry: Entry?
    private var liveEntries: [Entry]?
    public private(set) var entries: [Entry] {
        get {
            var all = helperEntries
            if let updateEntry { all.append(updateEntry) }
            all += liveEntries ?? []
            return all.sorted { $0.changed > $1.changed }
        }
        set {
            updateEntry = newValue.first { $0.kind == .updates }
            let live = newValue.filter { $0.kind.liveOnly }
            liveEntries = live.isEmpty ? nil : live
            helperEntries = newValue.filter { $0.kind != .updates && !$0.kind.liveOnly }
        }
    }

    public init() {}

    var valid: Bool {
        (!keepDiskHistory || warnOnDiskLoss) &&
            (folderRoots == nil || (keepDiskHistory && (1...Self.folderLimit).contains(measuredFolders.count)
                && measuredFolders.isSubset(of: TrackedFolder.presets))) &&
            (resourceFolders == nil || (!detailedFolders.isEmpty && detailedFolders.isSubset(of: measuredFolders)
                && detailedFolders.allSatisfy(\.managed))) &&
            !helperEntries.contains { $0.kind == .updates || $0.kind.liveOnly || ($0.kind == .backgroundLoss && !$0.fromHelper) } &&
            liveEntries?.contains { !$0.kind.liveOnly || $0.fromHelper } != true &&
            (updateEntry == nil || (updateEntry?.kind == .updates && updateEntry?.fromHelper == false)) &&
            entries.count <= Kind.allCases.count && entries.count == Set(entries.map(\.kind)).count
    }

    public mutating func observe(_ kind: Kind, active: Bool, helper: Bool, at now: Date, newOffer: Bool = false,
                                 urgent: Bool = false) {
        let old = entries.first { $0.kind == kind }
        if let old, old.changed >= now { return }
        if !active {
            if var old, old.active, let index = entries.firstIndex(of: old) {
                old.active = false
                old.endedAt = now
                entries[index] = old
            }
            return
        }
        // Escalation reopens review once, preserving the snooze and one notice per episode.
        let replacement = newOffer && (kind == .updates || kind == .backgroundLoss || kind == .startup)
        if var old, old.active, kind != .malware && kind != .integrity && !replacement {
            if urgent, old.urgentAt == nil, let index = entries.firstIndex(of: old) {
                old.urgentAt = now
                old.acknowledged = false
                entries[index] = old
            }
            return
        }
        entries.removeAll { $0.kind == kind }
        entries.insert(Entry(kind: kind, date: now, fromHelper: helper, urgentAt: urgent ? now : nil,
                             snoozedUntil: old?.snoozedUntil, sent: old?.sent), at: 0)
    }

    public mutating func observeHealth(_ readings: [MacHealth.Item], rapid: StorageTrend.Pace.Warning?,
                                       growth: Bool?, at now: Date) {
        let current = MacHealth(readings, at: now)
        for signal in HealthSignal.allCases {
            let kind = Kind(signal)
            guard let item = current.items.first(where: { $0.id == kind.signal }),
                  item.needsReview || item.state == .measured, let date = item.observed else { continue }
            observe(kind, active: item.needsReview, helper: false, at: date, urgent: item.state == .urgent)
            if kind == .storage, let growth {
                observe(.growth, active: growth, helper: false, at: now)
                if let rapid, !(0...45).contains(now.timeIntervalSince(rapid.date)) { continue }
                observe(.rapidStorage, active: rapid != nil, helper: false, at: date,
                        urgent: rapid.map { $0.secondsToReserve <= 900 } ?? false)
            }
        }
    }

    public mutating func observeApps(_ issues: [PerformanceIncidents.Incident], at now: Date) {
        for kind in [Kind.appLoad, .unresponsive] {
            observe(kind, active: issues.contains { Kind($0) == kind }, helper: false, at: now)
        }
    }

    mutating func observeDiskLoss(_ status: BackgroundProtection.Status) {
        if warnOnDiskLoss, let warning = status.disk?.warning {
            // A gap alone cannot clear an earlier warning. A new measured interval
            // after that gap gets its own link, preserving snooze and delivery limits.
            let fresh = status.diskHistory(at: status.date).first?.warningDate == status.date
            observe(.backgroundLoss, active: warning, helper: true, at: status.date,
                    newOffer: fresh, urgent: warning && status.lowSpace)
        }
    }

    mutating func observe(_ status: BackgroundProtection.Status) {
        observeDiskLoss(status)
        if status.freeBytes != nil {
            observe(.storage, active: status.lowSpace, helper: true, at: status.date)
        }
        observe(.thermal, active: status.thermalWarning, helper: true, at: status.date)
        observe(.coverage, active: status.needsCoverageReview, helper: true, at: status.date)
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
