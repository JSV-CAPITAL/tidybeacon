import CoveCore
import SwiftUI

@MainActor @Observable
final class StorageTrends {
    static let limits = [1, 5, 10, 20, 50, 100]
    let home: URL
    private let store: StorageTrendStore
    private let defaults: UserDefaults
    private(set) var recording: Bool
    private static let timelineKey = "storageTimeline.v1"
    private(set) var timeline = StorageTimeline()
    private(set) var timelineProblem: String?
    private(set) var adaptive = false
    @ObservationIgnored private var samplingPolicy = StorageTimeline.Sampling()
    @ObservationIgnored private var adaptiveMeasurement = false
    private(set) var watching: Set<TrackedFolder>
    private(set) var includeResources: Bool
    private(set) var unavailable = Set<TrackedFolder>()
    private(set) var history = StorageTrend()
    private(set) var current: StorageTrend.Point?
    @ObservationIgnored private var livePeak = StorageTrend.LivePeak()
    @ObservationIgnored private var hourlyPeak = StorageTrend.LivePeak(interval: 3600)
    @ObservationIgnored private var allocationAttempt: Date?
    private(set) var sampling: Task<Void, Never>?
    private(set) var comparingVolumes = false
    private(set) var allocations = [DiskDiagnostics.Allocation]()
    private(set) var allocationUnavailable = false
    private(set) var growth: StorageTrend.Growth?
    private var pace = StorageTrend.Pace()
    var diskInterval: TimeInterval { adaptive && recording ? pace.sampleInterval : 20 }
    var forecast: StorageTrend.Pace.Warning? {
        guard recording, let value = pace.forecast, (0...45).contains(Date.now.timeIntervalSince(value.date)) else { return nil }
        return value
    }
    var rapid: StorageTrend.Pace.Warning? {
        guard let value = pace.warning, (0...45).contains(Date.now.timeIntervalSince(value.date)) else { return nil }
        return value
    }
    private(set) var warning: String?
    private(set) var folderWarning: String?
    private(set) var investigation: StorageInvestigation?
    private(set) var investigating: String?
    private(set) var automaticChecks: Bool
    @ObservationIgnored private var spikeChecks = StorageSpikeChecks()
    @ObservationIgnored private var automaticInquiry = false
    var historyDays = 7
    @ObservationIgnored private var inquiry: Task<Void, Never>?
    @ObservationIgnored private var inquiryID: UUID?
    @ObservationIgnored private var inquiryRules: IgnoreList?
    private(set) var measuring = false
    private(set) var clearing = false
    @ObservationIgnored private var measurement: Task<Void, Never>?
    @ObservationIgnored private var pending: Task<Void, Never>?
    @ObservationIgnored private var lastAttempt: Date?
    @ObservationIgnored private var checkedDrop = false
    var limitGB: Int {
        didSet {
            defaults.set(limitGB, forKey: "dropLimitGB")
            refreshGrowth()
        }
    }

    var alert: String? {
        guard let growth else { return nil }
        if growth.drop > 0 { return "Free space fell by \(bytes(growth.drop)) in the last 24 hours" }
        if let increase = growth.increases.first, increase.bytes >= Int64(limitGB) * 1_000_000_000 {
            return "\(increase.folder.name) grew by \(bytes(increase.bytes)) in the last 24 hours"
        }
        return growth.recurring.first.map {
            "Repeated growth · \($0.folder?.name ?? "Home volume") · +\(bytes($0.bytes)) over \($0.days) days"
        }
    }

    var reviewFolder: TrackedFolder? {
        guard let growth else { return nil }
        if let increase = growth.increases.first,
           growth.drop > 0 || increase.bytes >= Int64(limitGB) * 1_000_000_000 {
            return increase.folder
        }
        return growth.recurring.first?.folder
    }

    private func refreshGrowth() {
        growth = current.flatMap { point in
            history.growth(to: point, live: livePeak.highest, threshold: Int64(limitGB) * 1_000_000_000,
                           tracking: watching.subtracting(unavailable), hourlyPeak: hourlyPeak.highest)
        }
    }

    init(home: URL = FileManager.default.homeDirectoryForCurrentUser, defaults: UserDefaults = .standard) {
        self.home = home
        self.defaults = defaults
        store = StorageTrendStore(home: home)
        let saved = defaults.integer(forKey: "dropLimitGB")
        limitGB = Self.limits.contains(saved) ? saved : 10
        recording = !defaults.bool(forKey: "storageHistoryPaused")
        automaticChecks = defaults.bool(forKey: "investigateStorageSpikes")
        let restored = TrackedFolder.restore(defaults.stringArray(forKey: "storageFolders") ?? [], home: home)
        watching = restored
        includeResources = restored.contains(where: \.managed) && defaults.bool(forKey: "trackManagedStorage")
        timeline = StorageTimeline(saved: defaults.data(forKey: Self.timelineKey))
        adaptive = timeline.enabled && recording && !restored.isEmpty && defaults.bool(forKey: "adaptiveStorageChecks")
        if timeline.unreadable {
            timelineProblem = "Couldn’t read the saved timeline. Clear it to start again."
        } else if timeline.enabled {
            saveTimeline()
        }
        update()
    }

    func resetTimeline(enabled: Bool) {
        setAdaptive(false)
        timeline.reset(enabled: enabled)
        saveTimeline()
    }

    func setAdaptive(_ enabled: Bool) {
        adaptive = enabled && timeline.enabled && recording && !watching.isEmpty && !clearing
        defaults.set(adaptive, forKey: "adaptiveStorageChecks")
        samplingPolicy = .init()
        if adaptiveMeasurement { stopMeasuring() }
    }

    private func saveTimeline() {
        do {
            if let data = try timeline.encoded() {
                defaults.set(data, forKey: Self.timelineKey)
            } else {
                defaults.removeObject(forKey: Self.timelineKey)
            }
            timelineProblem = nil
        } catch {
            timelineProblem = "Couldn’t save the storage timeline. Some events may be missing after restart."
        }
    }

    func setResourceTracking(_ enabled: Bool) {
        guard !clearing, !enabled || (recording && watching.contains(where: \.managed)) else { return }
        stopMeasuring()
        resetInvestigation()
        includeResources = enabled
        defaults.set(enabled, forKey: "trackManagedStorage")
        update()
        if enabled { measureFolders() }
    }

    func observe(available: Int64?, total: Int64?, volume: UUID?, reserve: StorageReserve, processes: ProcessReport? = nil) {
        guard recording, !clearing else {
            if timeline.observe(nil, volume: nil, threshold: 0, rapid: nil) { saveTimeline() }
            return
        }
        current = StorageTrend.Point(available: available, total: total)
        pace.observe(current, volume: volume, reserve: reserve)
        if timeline.observe(current, volume: volume, threshold: Int64(limitGB) * 1_000_000_000,
                            rapid: pace.warning, processes: processes) {
            saveTimeline()
        }
        if let current {
            livePeak.observe(current)
            hourlyPeak.observe(current)
        }
        if !watching.isEmpty { checkExclusions(IgnoreList(defaults: defaults)) }
        refreshGrowth()
        let activeLoss = timeline.enabled && timeline.events.first?.status == .active
        let interval: TimeInterval = activeLoss && adaptive ? 60 : (growth?.drop ?? 0) > 0 ? 900 : 3600
        if Date().timeIntervalSince(allocationAttempt ?? .distantPast) >= interval { sampleVolumes() }
        update()
        let elapsed = Date().timeIntervalSince(lastAttempt ?? .distantPast)
        if (growth?.drop ?? 0) == 0 { checkedDrop = false }
        let spike = (growth?.drop ?? 0) > 0 ||
            (growth?.increases.first?.bytes ?? 0) >= Int64(limitGB) * 1_000_000_000
        let ready = !measuring && investigating == nil && current != nil && warning == nil && !history.measurements.isEmpty
        let latest = timeline.events.first
        let due = adaptive && samplingPolicy.begin(current, volume: volume, ready: ready && elapsed >= 10,
                                                    low: latest?.status == .active ? latest?.low : nil)
        if automaticChecks, !watching.isEmpty,
           spikeChecks.begin(spike: spike, rapid: rapid != nil, ready: ready) {
            investigate(since: Date().addingTimeInterval(-86_400), automatic: true)
            return
        }
        if due {
            measureFolders(adapting: true)
        } else if elapsed >= 6 * 3600 || (elapsed >= 900 && !checkedDrop && (growth?.drop ?? 0) > 0) {
            measureFolders()
        }
    }

    func setRecording(_ enabled: Bool) {
        recording = enabled
        defaults.set(!enabled, forKey: "storageHistoryPaused")
        if !enabled {
            if timeline.observe(nil, volume: nil, threshold: 0, rapid: nil) { saveTimeline() }
            setAutomaticChecks(false)
            setAdaptive(false)
            if includeResources { resetInvestigation() }
            stopMeasuring()
            current = nil
            pace = .init()
            livePeak = .init()
            hourlyPeak = .init(interval: 3600)
            setComparingVolumes(false)
            growth = nil
        }
    }

    func setAutomaticChecks(_ enabled: Bool) {
        automaticChecks = enabled && recording && !watching.isEmpty
        defaults.set(automaticChecks, forKey: "investigateStorageSpikes")
        if !automaticChecks {
            if automaticInquiry || investigation?.automatic == true { resetInvestigation() }
            spikeChecks = .init()
        }
    }

    func clearRapidChecks() {
        if automaticInquiry { resetInvestigation() }
        update(clearRapidChecks: true)
    }

    func setComparingVolumes(_ enabled: Bool) {
        sampling?.cancel()
        sampling = nil
        allocationAttempt = nil
        allocationUnavailable = false
        allocations = []
        comparingVolumes = recording && enabled
        if comparingVolumes { sampleVolumes() }
    }

    // Keep only role totals from this session. Never retain volume names or snapshot details.
    func sampleVolumes() {
        guard comparingVolumes, recording, sampling == nil, !clearing else { return }
        allocationAttempt = .now
        let counts = adaptive && timeline.enabled
        let job = Task.detached(priority: .utility) { [home] in
            try DiskDiagnostics.allocation(home: home, countSnapshots: counts)
        }
        sampling = Task {
            let next = await withTaskCancellationHandler { try? await job.value } onCancel: { job.cancel() }
            guard !Task.isCancelled else { return }
            sampling = nil
            allocationUnavailable = next == nil
            let cutoff = Date().addingTimeInterval(-86_400)
            allocations.removeAll { $0.date < cutoff }
            guard let next else { return }
            allocations.removeAll { next.changes(from: $0) == nil }
            if allocations.count >= 48 { allocations.removeFirst() }
            allocations.append(next)
        }
    }

    func setWatching(_ folder: TrackedFolder, enabled: Bool) {
        folderWarning = nil
        if enabled, folder.overlaps(watching, home: home) {
            folderWarning = "This location overlaps a tracked folder. Deselect it first to avoid counting files twice."
            return
        }
        if enabled, case .custom = folder, watching.subtracting(TrackedFolder.presets).count >= TrackedFolder.customLimit {
            folderWarning = "Remove a custom folder before adding another. You can track up to \(TrackedFolder.customLimit)."
            return
        }
        resetInvestigation()
        stopMeasuring()
        if enabled { watching.insert(folder) } else { watching.remove(folder) }
        if watching.isEmpty {
            setAutomaticChecks(false)
            setAdaptive(false)
        }
        if !watching.contains(where: \.managed) {
            includeResources = false
            defaults.removeObject(forKey: "trackManagedStorage")
        }
        unavailable.remove(folder)
        refreshGrowth()
        defaults.set(watching.map(\.rawValue), forKey: "storageFolders")
        update()
        if enabled { measureFolders() }
    }

    func addFolder(_ url: URL) {
        guard recording, !clearing else { return }
        guard let folder = TrackedFolder(folder: url, home: home, ignoring: IgnoreList(defaults: defaults)) else {
            folderWarning = "Choose a local folder under your home folder. Protected, ignored, synced or linked folders and code repositories are excluded."
            return
        }
        setWatching(folder, enabled: true)
    }

    func resetInvestigation() {
        inquiry?.cancel()
        if automaticInquiry { spikeChecks.finish(complete: true) }
        automaticInquiry = false
        inquiryID = nil
        inquiryRules = nil
        investigating = nil
        investigation = nil
    }

    func checkExclusions(_ rules: IgnoreList) {
        if let inquiryRules, inquiryRules != rules { resetInvestigation() }
        let excluded = watching.subtracting(unavailable).filter { rules.overlaps($0.location(in: home)) }
        if !excluded.isEmpty {
            unavailable.formUnion(excluded)
            refreshGrowth()
        }
    }

    func investigate(since start: Date, automatic: Bool = false) {
        guard !clearing, investigating == nil else { return }
        guard !automatic || (automaticChecks && recording && !watching.isEmpty) else { return }
        automaticInquiry = automatic
        let trigger = automatic ? rapid : nil
        if let trigger { update(rapidCheck: .init(trigger)) }
        stopMeasuring()
        let rules = IgnoreList(defaults: defaults)
        let id = UUID()
        inquiryID = id
        inquiryRules = rules
        investigation = nil
        investigating = "Checking folders…"
        let job = Task.detached(priority: .utility) { [self, home, history, watching, includeResources, recording] in
            try StorageInvestigation(home: home, ignoring: rules, watching: watching, history: history, since: start,
                                     automatic: automatic, includeResources: recording && includeResources, isRunning: appIsRunning) { folder in
                Task { @MainActor in
                    guard self.inquiryID == id else { return }
                    self.investigating = "Measuring \(folder.name)…"
                }
            }
        }
        inquiry = Task {
            let report = await withTaskCancellationHandler {
                try? await job.value
            } onCancel: { job.cancel() }
            guard !Task.isCancelled, inquiryID == id else { return }
            inquiryID = nil
            investigating = nil
            automaticInquiry = false
            guard let report, rules == IgnoreList(defaults: defaults) else {
                folderWarning = "The storage check couldn’t finish or exclusions changed. Try again."
                return
            }
            investigation = report
            if automaticChecks { spikeChecks.finish(complete: report.unavailable.isEmpty) }
            if recording && !watching.isEmpty {
                lastAttempt = report.date
                checkedDrop = (growth?.drop ?? 0) > 0
                let readings = report.items.map(\.reading).filter { watching.contains($0.folder) }
                unavailable = watching.subtracting(readings.map(\.folder))
                update(readings, rapidCheck: trigger.map { .init($0, report: report) })
            }
        }
    }

    func measureFolders(adapting: Bool = false) {
        guard recording, !clearing, !measuring, investigating == nil, !watching.isEmpty else { return }
        guard !adapting || adaptive else { return }
        adaptiveMeasurement = adapting
        lastAttempt = .now
        checkedDrop = (growth?.drop ?? 0) > 0
        measuring = true
        let rules = IgnoreList(defaults: defaults)
        let job = Task.detached(priority: .utility) { [home, watching, includeResources, history] in
            try watching.compactMap { folder in
                try Task.checkCancellation()
                return try folder.measure(home: home, ignoring: rules, includeResources: includeResources,
                                          matching: adapting ? history : nil)
            }
        }
        measurement = Task {
            let result = await withTaskCancellationHandler {
                try? await job.value
            } onCancel: { job.cancel() }
            guard !Task.isCancelled else { return }
            measuring = false
            adaptiveMeasurement = false
            guard let result, rules == IgnoreList(defaults: defaults) else {
                unavailable = watching
                refreshGrowth()
                return
            }
            unavailable = watching.subtracting(result.map(\.folder))
            if let reading = Disk()?.reading {
                current = reading
                livePeak.observe(reading)
                hourlyPeak.observe(reading)
            }
            update(result)
        }
    }

    private func stopMeasuring() {
        measurement?.cancel()
        if !adaptiveMeasurement { lastAttempt = nil }
        adaptiveMeasurement = false
        measuring = false
    }

    // Serialize preference changes, completed measurements and clearing in the order requested.
    private func update(_ measured: [StorageTrend.Measurement] = [], rapidCheck: StorageTrend.RapidCheck? = nil,
                        clearRapidChecks: Bool = false) {
        let boundaries = measured.isEmpty ? [] : timeline.events.flatMap { [$0.start.date, $0.low.date] }
        pending = Task { [pending, current, watching, includeResources] in
            await pending?.value
            do {
                history = try await store.update(point: current, watching: watching, measured: measured,
                                                 includeResources: includeResources, rapidCheck: rapidCheck,
                                                 clearRapidChecks: clearRapidChecks, preserving: boundaries)
                warning = nil
            } catch {
                warning = "Couldn’t read or save storage history. Check Application Support access or clear the saved history."
            }
            refreshGrowth()
        }
    }

    func clear() {
        guard !clearing else { return }
        clearing = true
        resetInvestigation()
        folderWarning = nil
        setRecording(false)
        pending = Task { [pending] in
            await pending?.value
            defer { clearing = false }
            do {
                try await store.clear()
                resetTimeline(enabled: false)
                history = StorageTrend()
                watching = []
                includeResources = false
                defaults.removeObject(forKey: "trackManagedStorage")
                unavailable = []
                defaults.removeObject(forKey: "storageFolders")
                warning = nil
            } catch {
                warning = "Couldn’t clear storage history. Recording is paused. Check access or reopen TidyBeacon and try again."
            }
        }
    }
}
