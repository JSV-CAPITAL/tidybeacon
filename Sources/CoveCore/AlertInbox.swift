import Darwin
import Foundation

public extension TrackedFolder {
    /// A narrower scope occupies the same slot as its parent preset.
    var monitoringPreset: Self {
        guard case .custom(let path) = self else { return self }
        if path.hasPrefix("Downloads/") { return .downloads }
        if path.hasPrefix("Movies/") { return .movies }
        return self
    }
}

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
            if !newValue { folderRoots = nil; scopeParents = nil; resourceFolders = nil }
        }
    }
    // Explicit subfolder consent pins both the chosen directory and the containing preset.
    public static let folderLimit = 3
    private(set) var folderRoots: [TrackedFolder: Stamp]?
    private(set) var scopeParents: [TrackedFolder: Stamp]?
    public var measuredFolders: Set<TrackedFolder> { Set((folderRoots ?? [:]).keys) }

    public func measurement(in preset: TrackedFolder) -> TrackedFolder? {
        measuredFolders.first { $0.monitoringPreset == preset }
    }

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
            if folder != folder.monitoringPreset, folderRoots?[folder] != nil {
                scopeParents?[folder.monitoringPreset] = nil
                if scopeParents?.isEmpty == true { scopeParents = nil }
            }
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

    /// An in-memory result of a complete read. Testing does not authorize future access.
    public struct CoverageTest: Sendable {
        public var folder: TrackedFolder { reading.folder }
        public var bytes: Int64 { reading.bytes }
        fileprivate let reading: StorageTrend.Measurement
        fileprivate let parent: Stamp
        fileprivate let home: URL
        fileprivate let rules: IgnoreList
        fileprivate let selection: [TrackedFolder: Stamp]?
    }

    public func checkCoverage(_ preset: TrackedFolder, home: URL, ignoring rules: IgnoreList,
                              subfolder: URL? = nil) throws -> CoverageTest {
        guard TrackedFolder.presets.contains(preset) else { throw SpaceInventory.CoverageIssue.excluded }
        let before = directoryInfo(preset.location(in: home)).map(Stamp.init)
        let reading = try sampleFolder(preset, home: home, ignoring: rules, sample: .now, started: .now,
                                       preflight: true, subfolder: subfolder)
        guard let before, directoryInfo(preset.location(in: home)).map(Stamp.init) == before
        else { throw SpaceInventory.CoverageIssue.changed }
        return CoverageTest(reading: reading, parent: before, home: home, rules: rules, selection: folderRoots)
    }

    public mutating func monitor(_ test: CoverageTest, home: URL, ignoring rules: IgnoreList,
                                 confirmed: Bool, approved: Bool, now: Date = .now) throws {
        guard confirmed else { return }
        let folder = test.folder
        let preset = folder.monitoringPreset
        let location = folder.location(in: home)
        let previous = measurement(in: preset)
        guard approved, warnOnDiskLoss, keepDiskHistory, folder != preset, previous != folder,
              (0..<300).contains(now.timeIntervalSince(test.reading.date)),
              previous != nil || measuredFolders.count < Self.folderLimit,
              folderRoots == test.selection, home == test.home, rules == test.rules,
              TrackedFolder(folder: location, home: home, ignoring: rules) == folder,
              Scanner(home: home).permitsExplorerFolder(location),
              directoryInfo(location).map(Stamp.init) == test.reading.root,
              directoryInfo(preset.location(in: home)).map(Stamp.init) == test.parent
        else { throw SpaceInventory.CoverageIssue.changed }
        if let previous { try setMeasurement(previous, enabled: false, home: home, ignoring: rules) }
        if folderRoots == nil { folderRoots = [:] }
        if scopeParents == nil { scopeParents = [:] }
        folderRoots?[folder] = test.reading.root
        scopeParents?[preset] = test.parent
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
        try checkCoverage(folder, home: home, ignoring: rules, subfolder: subfolder).bytes
    }

    func sampleFolder(_ folder: TrackedFolder, home: URL, ignoring rules: IgnoreList, sample: Date,
                      started: Date, preflight: Bool = false, subfolder: URL? = nil, entryLimit: Int = 50_000,
                      budget: Duration = .seconds(4), pass: FolderSurvey.Pass? = nil,
                      detail: ((BackgroundResources) -> Void)? = nil) throws -> StorageTrend.Measurement {
        typealias Issue = SpaceInventory.CoverageIssue
        try Task.checkCancellation()
        let container = folder.monitoringPreset
        let active = measurement(in: container)
        guard TrackedFolder.presets.contains(container),
              (preflight ? folder == container : (keepDiskHistory && active == folder && subfolder == nil))
        else { throw Issue.excluded }
        let preset = container.location(in: home)
        let url = subfolder ?? folder.location(in: home)
        guard !rules.overlaps(url), !container.overlaps(measuredFolders.subtracting([active ?? container]), home: home)
        else { throw Issue.excluded }
        let began = Date.now
        guard (0...20).contains(began.timeIntervalSince(started)) else { throw Issue.unaligned }
        let deadline = ContinuousClock.now + budget
        guard let parent = directoryInfo(preset) else { throw errno == ENOENT ? Issue.missing : Issue.inaccessible }
        if let pin = scopeParents?[container] ?? folderRoots?[container], !TrashRecovery.sameObject(pin, parent) {
            throw Issue.replaced
        }
        let target: TrackedFolder
        if subfolder != nil || folder != container {
            guard container == .downloads || container == .movies,
                  url.pathComponents.starts(with: preset.pathComponents), url.pathComponents.count > preset.pathComponents.count,
                  let child = TrackedFolder(folder: url, home: home, ignoring: rules),
                  child.monitoringPreset == container, preflight || child == folder,
                  Scanner(home: home).permitsExplorerFolder(url) else { throw Issue.excluded }
            target = child
        } else { target = folder }
        guard let root = directoryInfo(url), directoryInfo(preset).map(Stamp.init) == Stamp(parent) else { throw Issue.changed }
        let pinned = folderRoots?[target]
        if let pinned, !TrashRecovery.sameObject(pinned, root) { throw Issue.replaced }
        guard root.st_uid == getuid(), root.st_dev == directoryInfo(home)?.st_dev,
              root.st_flags & UInt32(SF_DATALESS) == 0 else { throw Issue.unsupported }
        let limit = SpaceInventory.AggregateLimit(root: Stamp(root), entries: entryLimit, deadline: deadline, pass: pass)
        let inventory: SpaceInventory
        let tracking = !preflight && detail != nil && detailedFolders.contains(folder) ? folder : nil
        func record(_ resources: EnvironmentSnapshot?, partial: Bool, end: Date) throws {
            try Task.checkCancellation()
            guard began <= end, end.timeIntervalSince(started) <= 20 else { throw Issue.unaligned }
            guard directoryInfo(url).map(Stamp.init) == limit.root,
                  directoryInfo(preset).map(Stamp.init) == Stamp(parent) else { throw Issue.changed }
            guard let tracking, let resources, let detail else { return }
            detail(BackgroundResources(tracking, root: pinned ?? limit.root, snapshot: resources,
                                       date: sample + end.timeIntervalSince(started),
                                       partial: partial || pass?.resumed == true))
        }
        do {
            inventory = try SpaceInventory(url, home: home, rules: rules, aggregate: limit, tracking: tracking) { _, _ in }
        } catch let failure as SpaceInventory.PartialAggregate {
            try record(failure.resources, partial: true, end: .now)
            throw failure.issue
        } catch let issue as Issue {
            if pass?.survey.batch != nil { try record(nil, partial: true, end: .now) }
            throw issue
        } catch SpaceInventory.Failure.changed { throw Issue.changed }
        catch is SpaceInventory.Failure { throw Issue.inaccessible }
        try Task.checkCancellation()
        let end = Date.now
        let expired = ContinuousClock.now > deadline
        try record(inventory.resources, partial: expired || inventory.protected > 0 || inventory.skipped > 0 ||
                    inventory.ignored > 0, end: end)
        guard inventory.ignored == 0 else { throw Issue.excluded }
        guard inventory.protected == 0 else { throw Issue.unsupported }
        guard inventory.skipped == 0 else { throw Issue.inaccessible }
        guard !expired else { throw Issue.timeLimit }
        if let pass, pass.resumed {
            try pass.finish()
            throw Issue.multiPass
        }
        return StorageTrend.Measurement(folder: target, date: sample + end.timeIntervalSince(started),
                                        bytes: inventory.measured, root: preflight ? limit.root : pinned ?? limit.root,
                                        started: sample + began.timeIntervalSince(started))
    }

    // Keep the legacy layout when reading summaries during migration.
    private enum CodingKeys: String, CodingKey {
        case afterQuit, deliveryFailed, helperEntries = "entries", updateEntry, liveEntries, diskLoss, diskHistory
        case folderRoots, resourceFolders, scopeParents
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
        let presets = Set(measuredFolders.map(\.monitoringPreset))
        let narrowed = presets.subtracting(measuredFolders)
        return (!keepDiskHistory || warnOnDiskLoss) &&
            (folderRoots == nil || (keepDiskHistory && (1...Self.folderLimit).contains(measuredFolders.count)
                && measuredFolders.count == presets.count && presets.isSubset(of: TrackedFolder.presets))) &&
            (narrowed.isEmpty ? scopeParents == nil : Set((scopeParents ?? [:]).keys) == narrowed) &&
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
