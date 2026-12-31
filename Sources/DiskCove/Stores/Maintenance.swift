import Combine
import SwiftUI
import CoveCore

@MainActor @Observable
final class Maintenance {
    private let defaults: UserDefaults
    let helper: BackgroundProtection
    var helperStatus: BackgroundProtection.Status?

    var helperWarning: String? {
        guard let result = helperStatus else { return nil }
        if result.flagged > 0 { return "Background helper · ClamAV flagged files. Review in Malware Scan." }
        if result.integrityChanges > 0 { return "Background helper · Review App Integrity changes." }
        if result.signatureIssue != nil { return "Background helper · Review ClamAV signatures" }
        if result.incomplete { return "Background helper · Incomplete check" }
        return nil
    }

    @ObservationIgnored private var timer: Task<Void, Never>?
    @ObservationIgnored private var scan: Task<Void, Never>?
    private(set) var running = false
    private(set) var pending: CareReport?
    private(set) var summaries: [CleanupSnapshot]
    // A reminder only. Never restore results, selections or authorization to run a scan.
    var resumeDeepScan: Bool {
        didSet {
            if resumeDeepScan { defaults.set(true, forKey: "resumeDeepScan") }
            else { defaults.removeObject(forKey: "resumeDeepScan") }
        }
    }
    // Keep only the dated estimate when returning from cloud review. Actions require a fresh scan.
    var goalDownloads: (date: Date, bytes: Int64, skipped: Int, guided: Int64)?
    var cleanupGoal: CleanupGoal? {
        didSet {
            goalDownloads = nil
            if let cleanupGoal {
                defaults.set(try? JSONEncoder().encode(cleanupGoal), forKey: "cleanupGoal")
            } else { defaults.removeObject(forKey: "cleanupGoal") }
        }
    }
    var goalDisk: Disk? {
        didSet { if remainingGoal == nil { goalDownloads = nil } }
    }
    var remainingGoal: Int64? {
        cleanupGoal?.remaining(at: goalDisk?.reading, volume: goalDisk?.volume)
    }

    func refreshGoal() {
        goalDisk = Disk()
    }

    func forgetSummaries() {
        summaries = []
        defaults.removeObject(forKey: "cleanupSummaries")
    }
    private(set) var problem: String?
    private(set) var reminderDue = false
    private(set) var lastScan: Date? {
        didSet { defaults.set(lastScan, forKey: "lastSmartScan") }
    }
    private var scanAnchor: Date? {
        didSet { defaults.set(scanAnchor, forKey: "backgroundAnchor") }
    }
    private var reminderAnchor: Date? {
        didSet { defaults.set(reminderAnchor, forKey: "reminderAnchor") }
    }
    private var retryAfter: Date?
    let protection: Protection
    private(set) var startupReviewID = UUID()
    private(set) var startupMonitor: StartupMonitor?
    private(set) var startupIssue: String?
    private(set) var checkingStartup = false
    private var nextStartup = Date.distantPast
    private(set) var monitorIntegrity: Bool
    private(set) var checkingIntegrity = false
    private(set) var integrityHistory = IntegrityHistory()
    private(set) var integrityProblem: String?
    private(set) var integrityEventsUnavailable = false
    private(set) var integrityUnreadable = false
    var canRefreshIntegrity: Bool { !integrityUnreadable && !checkingMalware && !running && !checkingVersions }
    @ObservationIgnored private var integrityWatch: MalwareWatch?
    @ObservationIgnored private var integrityChanges = MalwareChanges()
    private var nextIntegrity = Date.distantPast
    private enum Check: Hashable {
        case quick, downloads, applications, folder(WatchedFolder)

        var title: String {
            switch self {
            case .quick: "Quick Scan"
            case .downloads: "Downloads"
            case .applications: "Applications"
            case .folder(let folder): folder.url.lastPathComponent
            }
        }
    }
    private struct FolderCheck: Codable {
        let folder: WatchedFolder
        var since: Date
        var cursor: UInt64
        var gap: Bool?
    }
    private var locations: [FolderCheck] {
        didSet { defaults.set(try? JSONEncoder().encode(locations), forKey: "malwareFolders") }
    }
    var watchedFolders: [WatchedFolder] { locations.map(\.folder) }
    private var enabledWatches: [Check] {
        (watchDownloads ? [.downloads] : []) + (watchApps ? [.applications] : []) + watchedFolders.map(Check.folder)
    }
    private var currentWatch: Check?
    private(set) var handoffNotes = [ProtectionCoverage.Target: String]()
    private var lastWatch: [Check: Date] = [:]
    private var summariesByWatch: [Check: String] = [:]
    @ObservationIgnored private var watches: [Check: MalwareWatch] = [:]
    @ObservationIgnored private var watchIDs: [Check: UUID] = [:]
    @ObservationIgnored private var watchEngine: MalwareScanner?
    @ObservationIgnored private var watchIgnored = IgnoreList()
    @ObservationIgnored private var wake: AnyCancellable?
    @ObservationIgnored private var settle: Task<Void, Never>?
    @ObservationIgnored private var burstStart: Date?
    @ObservationIgnored private var performWatch: ((Bool) -> Void)?
    private var changes: [Check: MalwareChanges] = [:]
    // Only the automatic checks resume after relaunch. A manual rescan covers older
    // files too and must never become a background task.
    private var watchBatches: [ProtectionCoverage.Target: WatchBatch] = [:] {
        didSet {
            if watchBatches.isEmpty { defaults.removeObject(forKey: "protectionBatches") }
            else { defaults.set(try? JSONEncoder().encode(watchBatches), forKey: "protectionBatches") }
        }
    }
    private(set) var manualBatches: [ProtectionCoverage.Target: WatchBatch] = [:]
    // FSEvent hints contain paths and stay in memory. A restart may replay an event,
    // but must never acknowledge one that arrived after a sweep started.
    @ObservationIgnored private var batchEvents: [Check: (changes: MalwareChanges, through: UInt64)] = [:]
    private var watchUnavailable: Set<Check> = []
    private var eventGap: Set<Check> = []
    private var missedAppEvents = false
    var watchQueued: Bool { !watchBatches.isEmpty || changes.values.contains(where: \.pending) }
    var watchWarning: String? {
        if !watchUnavailable.isEmpty {
            return "File events unavailable. Periodic checks while idle can miss changes."
        }
        if missedAppEvents || !eventGap.isEmpty {
            return "Some file events were unavailable this session. Periodic checks can miss changes."
        }
        return nil
    }
    private var appsAnchor: Date { didSet { defaults.set(appsAnchor, forKey: "appsAnchor") } }
    var watchApps: Bool {
        didSet {
            resetMalwareCheck()
            appsAnchor = .now
            defaults.set(watchApps, forKey: "malwareApps")
            if watchApps { saveCursor(MalwareWatch.currentID, for: .applications) }
            configureWatch(.applications, enabled: watchApps)
        }
    }
    var malware: Bool { didSet { defaults.set(malware, forKey: "careMalware") } }
    private(set) var checkingMalware = false
    private var retries: [Check: (until: Date, message: String)] = [:]
    var malwareProblem: String? {
        guard !retries.isEmpty else { return nil }
        return retries.map { action, retry in
            let suffix = retry.until == .distantFuture ? "" : " Retry after \(retry.until.formatted())."
            return "\(action.title) · \(retry.message)\(suffix)"
        }.sorted().joined(separator: "\n")
    }
    private var malwareAnchor: Date { didSet { defaults.set(malwareAnchor, forKey: "malwareAnchor") } }
    private var downloadsAnchor: Date { didSet { defaults.set(downloadsAnchor, forKey: "downloadsAnchor") } }
    var malwareSchedule: Cadence {
        didSet {
            resetMalwareCheck()
            malwareAnchor = .now
            defaults.set(malwareSchedule.rawValue, forKey: "malwareCadence")
        }
    }
    var recursiveDownloads: Bool {
        didSet {
            defaults.set(recursiveDownloads, forKey: "malwareNestedDownloads")
            if oldValue != recursiveDownloads {
                discardProgress(.downloads, target: oldValue ? .nestedDownloads : .downloads)
            }
            guard watchDownloads else { return }
            resetMalwareCheck()
            configureWatch(.downloads, enabled: true)
        }
    }
    var watchDownloads: Bool {
        didSet {
            resetMalwareCheck()
            downloadsAnchor = .now
            if !watchDownloads { recursiveDownloads = false }
            defaults.set(watchDownloads, forKey: "malwareDownloads")
            if watchDownloads { saveCursor(MalwareWatch.currentID, for: .downloads) }
            configureWatch(.downloads, enabled: watchDownloads)
        }
    }
    var nextMalware: Date? { malwareSchedule.next(after: malwareAnchor).map { max($0, retries[.quick]?.until ?? .distantPast) } }
    private(set) var versionSources: UpdateSchedule {
        didSet { defaults.set(try? JSONEncoder().encode(versionSources), forKey: "versionSources") }
    }
    @ObservationIgnored private var scheduledReport: UpdateCheck?
    @ObservationIgnored private var checkingSources = Set<VersionSource>()
    @ObservationIgnored private var versionRevision = UUID()
    var versionProblem: String? {
        let failures = VersionSource.allCases.filter { versionSources.records[$0]?.coverage?.failed == true }
        return failures.isEmpty ? nil : "Incomplete check · " + failures.map(\.rawValue).joined(separator: ", ")
    }
    private(set) var checkingVersions = false
    var pendingVersions: UpdateCheck?
    var ignoredUpdates: Set<String> {
        didSet {
            if oldValue != ignoredUpdates { resetVersionRequests() }
            defaults.set(ignoredUpdates.sorted(), forKey: "ignoredUpdates")
        }
    }
    var deferredUpdates: [String: UpdateDeferral] {
        didSet {
            dueUpdates = Set(deferredUpdates.compactMap { key, value in
                value.remindAt.map { $0 <= Date.now } == true ? key : nil
            })
            if let data = try? JSONEncoder().encode(deferredUpdates) { defaults.set(data, forKey: "deferredUpdates") }
        }
    }
    private(set) var dueUpdates = Set<String>()
    func visible(_ report: UpdateCheck) -> UpdateCheck {
        report.visible(ignoring: ignoredUpdates, deferred: deferredUpdates)
    }

    func remindAboutUpdates(using health: HealthMonitor) {
        let due = deferredUpdates.filter { $0.value.remindAt.map { $0 <= Date.now } == true && !ignoredUpdates.contains($0.key) }
        let ids = Set(due.keys)
        if ids != dueUpdates { dueUpdates = ids }
        if let since = due.values.compactMap(\.remindAt).max() {
            health.notify("updateReminder", title: "Review deferred app updates",
                          body: "Check installed versions again in App Updates.", since: since)
        }
    }

    var updateSchedule: Cadence {
        didSet {
            resetVersionRequests()
            versionSources.reschedule(updateSchedule, at: .now)
            defaults.set(updateSchedule.rawValue, forKey: "versionCadence")
            defaults.removeObject(forKey: "versionAnchor")
        }
    }

    var nextUpdate: Date? { versionSources.records.values.map(\.next).min() }

    func scheduleVersionSource(_ source: VersionSource, enabled: Bool) {
        resetVersionRequests()
        versionSources.set(source, enabled: enabled, cadence: updateSchedule, at: .now)
    }

    func rotateStoreChecks(_ enabled: Bool) {
        resetVersionRequests()
        versionSources.rotateStore(enabled)
    }

    private func resetVersionRequests() {
        if checkingVersions { interrupt() }
        versionRevision = UUID()
        pendingVersions = nil
        scheduledReport = nil
    }

    var schedule: Cadence {
        didSet {
            if running { interrupt() }
            scanAnchor = schedule == .off ? nil : .now
            retryAfter = nil
            problem = nil
            defaults.set(schedule.rawValue, forKey: "backgroundCadence")
        }
    }
    var reminders: Cadence {
        didSet {
            defaults.set(reminders.rawValue, forKey: "reminderCadence")
            dismissReminder()
        }
    }
    var trashReminders: Bool {
        didSet {
            defaults.set(trashReminders, forKey: "trashReminders")
            invalidateTrashReminder()
        }
    }
    private(set) var trashWaiting: Int64?
    @ObservationIgnored private var nextTrashCheck = Date.distantPast
    @ObservationIgnored private var trashCheck: Task<Int64?, Never>?
    @ObservationIgnored private var trashCheckID = UUID()

    func invalidateTrashReminder() {
        trashCheck?.cancel()
        trashCheck = nil
        trashCheckID = UUID()
        trashWaiting = nil
        nextTrashCheck = .distantPast
    }

    private func checkTrash(workspace: Workspace, health: HealthMonitor) {
        guard trashReminders, let history = workspace.history, trashCheck == nil else { return }
        guard nextTrashCheck <= .now else {
            if trashWaiting != nil { notifyTrash(health) }
            return
        }
        let id = trashCheckID
        let job = Task.detached(priority: .background) { [inventory = workspace.trashInventory, ignored = workspace.ignored] in
            try? inventory.reminderBytes(history: history, ignoring: ignored)
        }
        trashCheck = job
        Task {
            let amount = await job.value
            guard id == trashCheckID else { return }
            trashCheck = nil
            guard !workspace.locked else { return }
            nextTrashCheck = .now + 6 * 3600
            trashWaiting = amount
            if amount != nil { notifyTrash(health) }
        }
    }

    private func notifyTrash(_ health: HealthMonitor) {
        health.notify("trashReminder", title: "Review previous cleanups",
                      body: "At least 1 GB of earlier cleanup items was found in Trash. Open Recovery Center to review.",
                      since: .now - 7 * 86_400)
    }

    var folders: [URL] {
        didSet { defaults.set(folders.map(\.path), forKey: "smartFolders") }
    }
    var skippedChecks: Set<CareTool> {
        didSet { defaults.set(skippedChecks.map(\.rawValue).sorted(), forKey: "smartSkippedChecks") }
    }
    var compareImages: Bool { didSet { defaults.set(compareImages, forKey: "smartImages") } }
    var copySelection: CopySelection {
        didSet { defaults.set(try? JSONEncoder().encode(copySelection), forKey: "smartCopySelection") }
    }
    let home: URL
    var mail: Bool { didSet { defaults.set(mail, forKey: "careMail") } }
    var deep: Bool { didSet { defaults.set(deep, forKey: "careDeep") } }
    var trash: Bool { didSet { defaults.set(trash, forKey: "careTrash") } }
    var updates: Bool { didSet { defaults.set(updates, forKey: "careUpdates") } }
    var signatures: Bool { didSet { defaults.set(!signatures, forKey: "skipSignatures") } }
    var nextScan: Date? { schedule.next(after: scanAnchor).map { max($0, retryAfter ?? .distantPast) } }
    var nextReminder: Date? { reminders.next(after: reminderAnchor) }

    init(defaults: UserDefaults = .standard, home: URL = FileManager.default.homeDirectoryForCurrentUser) {
        self.defaults = defaults
        summaries = CleanupSnapshot.load(from: defaults.data(forKey: "cleanupSummaries"))
        resumeDeepScan = defaults.bool(forKey: "resumeDeepScan")
        cleanupGoal = CleanupGoal.load(defaults.data(forKey: "cleanupGoal"))
        goalDisk = Disk()
        protection = Protection(defaults: defaults)
        monitorIntegrity = defaults.bool(forKey: "monitorIntegrity")
        if let data = defaults.data(forKey: "integrityHistory") {
            do { integrityHistory = try IntegrityHistory.load(data) }
            catch {
                integrityUnreadable = true
                integrityProblem = "Checks paused. Couldn’t read saved comparisons. Forget history to start again."
            }
        }
        deep = defaults.bool(forKey: "careDeep")
        trash = defaults.bool(forKey: "careTrash")
        watchApps = defaults.bool(forKey: "malwareApps")
        appsAnchor = defaults.object(forKey: "appsAnchor") as? Date ?? .now
        self.home = home
        helper = BackgroundProtection(home: home)
        folders = (defaults.stringArray(forKey: "smartFolders") ?? [home.appending(path: "Downloads").path])
            .filter { $0.hasPrefix("/") && !$0.contains("\0") }
            .map { URL(filePath: $0, directoryHint: .isDirectory) }
        skippedChecks = Set((defaults.stringArray(forKey: "smartSkippedChecks") ?? [])
            .compactMap(CareTool.init(rawValue:))).intersection(CareOptions.standard)
        compareImages = defaults.bool(forKey: "smartImages")
        copySelection = defaults.data(forKey: "smartCopySelection").flatMap {
            try? JSONDecoder().decode(CopySelection.self, from: $0)
        } ?? .oldest
        malware = defaults.bool(forKey: "careMalware")
        malwareAnchor = defaults.object(forKey: "malwareAnchor") as? Date ?? .now
        downloadsAnchor = defaults.object(forKey: "downloadsAnchor") as? Date ?? .now
        malwareSchedule = Cadence(rawValue: defaults.string(forKey: "malwareCadence") ?? "") ?? .off
        watchDownloads = defaults.bool(forKey: "malwareDownloads")
        recursiveDownloads = defaults.bool(forKey: "malwareDownloads") && defaults.bool(forKey: "malwareNestedDownloads")
        let saved = defaults.data(forKey: "malwareFolders").flatMap {
            try? JSONDecoder().decode([FolderCheck].self, from: $0)
        } ?? []
        var registered = IgnoreList()
        locations = saved.prefix(5).filter { location in
            guard !registered.overlaps(location.folder.url) else { return false }
            registered.insert(location.folder.url)
            return true
        }
        mail = defaults.bool(forKey: "careMail")
        updates = defaults.bool(forKey: "careUpdates")
        deferredUpdates = defaults.data(forKey: "deferredUpdates").flatMap {
            try? JSONDecoder().decode([String: UpdateDeferral].self, from: $0)
        } ?? [:]
        ignoredUpdates = Set(defaults.stringArray(forKey: "ignoredUpdates") ?? [])
        let cadence = Cadence(rawValue: defaults.string(forKey: "versionCadence") ?? "") ?? .off
        updateSchedule = cadence
        let savedSources = defaults.data(forKey: "versionSources").flatMap {
            try? JSONDecoder().decode(UpdateSchedule.self, from: $0)
        }
        if cadence != .off, let savedSources, savedSources.records[.catalog] != nil {
            versionSources = savedSources
        } else {
            versionSources = UpdateSchedule(cadence: cadence, since: defaults.object(forKey: "versionAnchor") as? Date ?? .now)
        }
        signatures = !defaults.bool(forKey: "skipSignatures")
        schedule = Cadence(rawValue: defaults.string(forKey: "backgroundCadence") ?? "") ?? .off
        trashReminders = defaults.bool(forKey: "trashReminders")
        reminders = Cadence(rawValue: defaults.string(forKey: "reminderCadence") ?? "") ?? .off
        scanAnchor = defaults.object(forKey: "backgroundAnchor") as? Date
        reminderAnchor = defaults.object(forKey: "reminderAnchor") as? Date
        lastScan = defaults.object(forKey: "lastSmartScan") as? Date
        if let data = defaults.data(forKey: "protectionBatches"), data.count <= 512 * 1024,
           let saved = try? JSONDecoder().decode([ProtectionCoverage.Target: WatchBatch].self, from: data) {
            let active = Set(enabledWatches.map(coverageTarget))
            watchBatches = saved.filter { active.contains($0.key) }
        }
    }

    func options(background: Bool) -> CareOptions {
        var options = CareOptions(includeMail: !background && mail, includeUpdates: !background && updates, includeIntegrity: signatures,
                    includeMalware: !background && malware,
                    fileFolders: background ? folders.filter { $0.path == home.appending(path: "Downloads").path } : folders,
                    includeSimilar: !background && compareImages, copySelection: copySelection)
        options.excluded = skippedChecks
        return options
    }

    func start(workspace: Workspace, metrics: Metrics) {
        workspace.scanHealth = metrics.health
        metrics.health.loadInbox(helper)
        loadStartup()
        helperStatus = helper.status
        protection.mergeRefresh(helper.signatureRefresh)
        guard timer == nil else { return }
        performWatch = { [weak self, weak workspace, weak metrics] eventsOnly in
            guard let self, let workspace, let metrics else { return }
            pollMalware(workspace: workspace, metrics: metrics, eventsOnly: eventsOnly)
        }
        reconnectWatches(workspace: workspace)
        connectIntegrity(workspace.applications)
        wake = NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didWakeNotification)
            .sink { [weak self] _ in
                Task { @MainActor in self?.catchUp() }
            }
        timer = Task { [weak self, weak workspace, weak metrics] in
            while !Task.isCancelled {
                guard let self, let workspace, let metrics else { return }
                if let oldest = helperStatus?.oldestLoss, oldest <= Date.now - 604_800 {
                    metrics.health.loadInbox(helper)
                    helperStatus = helper.status
                }
                if !workspace.locked, !helper.isChecking {
                    if var inbox = metrics.health.inbox, !coverageBusy {
                        let latest = protection.coverage.entries()
                        let targets = coverageTargets
                        let observed = targets.compactMap { target in latest.first { $0.target == target } }
                        let gap = workspace.configurationWarning || integrityProblem != nil ||
                            observed.contains { !$0.outcome.isComplete }
                        // App checks cannot clear a gap that the independent helper still reports.
                        if gap || (helperStatus?.needsCoverageReview != true && observed.count == targets.count) {
                            inbox.observe(.coverage, active: gap, helper: false, at: .now)
                            metrics.health.saveInbox(inbox)
                        }
                    }
                    workspace.beaconUpdates.checkIfDue()
                    if scan == nil { protection.updateIfDue(workspace: workspace, metrics: metrics) }
                    if schedule.due(since: scanAnchor, now: .now, retryAfter: retryAfter) && scan == nil {
                        run(workspace: workspace, metrics: metrics)
                    } else if let nextUpdate, nextUpdate <= .now, scan == nil,
                              workspace.ignored == IgnoreList(defaults: defaults) {
                        checkVersions(workspace: workspace, metrics: metrics)
                    } else if scan == nil, !protection.refreshing {
                        pollStartup(workspace)
                        pollIntegrity(workspace)
                        pollMalware(workspace: workspace, metrics: metrics, eventsOnly: false)
                    }
                    if scan == nil { checkTrash(workspace: workspace, health: metrics.health) }
                    remindAboutUpdates(using: metrics.health)
                    reminderDue = reminders.due(since: reminderAnchor, now: .now)
                    if reminderDue, let nextReminder {
                        metrics.health.notify("maintenance", title: "Time for a Mac checkup",
                            body: "Open TidyBeacon Assistant to review your recommendations.", since: nextReminder)
                    }
                }
                try? await Task.sleep(for: .seconds(60))
            }
        }
    }

    func reviewStartup(_ workspace: Workspace) {
        workspace.startupOwner = nil
        workspace.reviewTool = nil
        startupReviewID = UUID()
        workspace.page = .startup
    }

    func loadStartup() {
        do {
            startupMonitor = try helper.startupMonitor()
            startupIssue = nil
        } catch {
            startupIssue = "Couldn’t read launch monitoring settings. Check Application Support and helper compatibility."
        }
    }

    func setStartupMonitoring(_ enabled: Bool, workspace: Workspace) {
        if checkingStartup { interrupt() }
        do {
            try helper.setStartupMonitoring(enabled)
            loadStartup()
            if enabled { pollStartup(workspace, force: true) }
        } catch {
            startupIssue = "Couldn’t change monitoring. Refresh settings before trying again."
        }
    }

    func pollStartup(_ workspace: Workspace, force: Bool = false) {
        guard let consent = startupMonitor, scan == nil, !workspace.locked, !helper.isChecking,
              force || nextStartup <= .now, workspace.ignored == IgnoreList(defaults: defaults) else { return }
        let ignored = workspace.ignored
        let now = Date.now
        checkingStartup = true
        let job = Task.detached(priority: .background) { [helper, startup = workspace.startup] in
            try helper.checkStartup(startup, since: consent, ignoring: ignored, at: now)
        }
        scan = Task {
            let result = await withTaskCancellationHandler { await job.result } onCancel: { job.cancel() }
            guard !Task.isCancelled else { return }
            scan = nil
            checkingStartup = false
            nextStartup = .now + 900
            guard workspace.ignored == ignored else { return }
            workspace.scanHealth?.loadInbox(helper)
            do {
                startupMonitor = try result.get()
                startupIssue = nil
                if startupMonitor?.event?.date == now {
                    workspace.scanHealth?.notify("startup", title: "Review launch jobs",
                        body: "Open Background Items to review changes or gaps in coverage.", since: now,
                        tracked: .startup, authorized: { [weak monitor = self] in monitor?.startupMonitor?.event?.date == now })
                }
            } catch {
                loadStartup()
                startupIssue = "Couldn’t finish the launch check. Review access and try again."
            }
            performWatch?(false)
        }
    }

    private func connectIntegrity(_ apps: Applications) {
        integrityWatch = nil
        integrityChanges = MalwareChanges(missedEvents: true)
        nextIntegrity = .distantPast
        guard monitorIntegrity, !integrityUnreadable else { return }
        integrityWatch = MalwareWatch(applications: apps) { [weak self] batch in
            Task { @MainActor in
                guard let self, self.monitorIntegrity else { return }
                self.integrityChanges.merge(batch)
            }
        }
        integrityEventsUnavailable = integrityWatch == nil
    }

    func setIntegrity(_ enabled: Bool, workspace: Workspace) {
        if checkingIntegrity { interrupt() }
        monitorIntegrity = enabled
        defaults.set(enabled, forKey: "monitorIntegrity")
        connectIntegrity(workspace.applications)
        if enabled { pollIntegrity(workspace) }
    }

    func forgetIntegrity(workspace: Workspace) {
        guard !checkingIntegrity else { return }
        setIntegrity(false, workspace: workspace)
        integrityHistory = IntegrityHistory()
        integrityUnreadable = false
        integrityProblem = nil
        defaults.removeObject(forKey: "integrityHistory")
    }

    func pollIntegrity(_ workspace: Workspace, force: Bool = false) {
        guard monitorIntegrity, !integrityUnreadable, scan == nil, !workspace.locked, !helper.isChecking,
              force || (integrityChanges.pending && integrityProblem == nil) || nextIntegrity <= .now else { return }
        let changes = integrityChanges
        let ignored = workspace.ignored
        checkingIntegrity = true
        protection.coverage.record(.integrity, .interrupted)
        let job = Task.detached(priority: .background) { [integrityHistory, apps = workspace.applications,
                                                           startup = workspace.startup, verifier = workspace.integrity] in
            try integrityHistory.refreshing(applications: apps, startup: startup, verifier: verifier,
                                            ignoring: ignored, changes: changes, full: force)
        }
        scan = Task {
            let result = await withTaskCancellationHandler { await job.result } onCancel: { job.cancel() }
            guard !Task.isCancelled else { return }
            scan = nil
            checkingIntegrity = false
            guard ignored == workspace.ignored else { return }
            // A busy Applications folder must not starve scheduled and event-driven malware checks.
            defer { performWatch?(false) }
            do {
                let history = try result.get()
                let data = try JSONEncoder().encode(history)
                guard data.count <= 2_000_000 else { throw CocoaError(.fileWriteOutOfSpace) }
                defaults.set(data, forKey: "integrityHistory")
                if let latest = history.notices.first, latest.id != integrityHistory.notices.first?.id {
                    workspace.scanHealth?.notify("integrity", title: "Review app integrity",
                        body: "Open App Integrity to review app or helper changes. This is a signature check only.",
                        since: latest.date)
                }
                let changesFound = history.notices.filter { item in !integrityHistory.notices.contains { $0.id == item.id } }
                let partial = history.unavailable > 0 || history.incompleteHelpers
                protection.coverage.record(.integrity, partial ? .comparison : .complete,
                                           checked: history.checked, alerts: changesFound.count)
                integrityHistory = history
                integrityProblem = nil
                integrityChanges.acknowledge(through: changes.latestID, scanned: changes)
                nextIntegrity = .now + 900
            } catch {
                protection.coverage.record(.integrity, .failed)
                integrityProblem = "Couldn’t complete the check or save results. Previous history kept. Retry after installations finish."
                nextIntegrity = .now + 900
            }
        }
    }

    func dismissReminder() {
        reminderAnchor = reminders == .off ? nil : .now
        reminderDue = false
    }

    func run(workspace: Workspace, metrics: Metrics) {
        guard !workspace.locked, scan == nil else { return }
        running = true
        problem = nil
        let operation = workspace.careOperation(background: true)
        let scanner = workspace.scanner
        let job = Task.detached(priority: .utility) { try await operation(scanner) { _, _ in } }
        scan = Task {
            let result = await withTaskCancellationHandler {
                await job.result
            } onCancel: { job.cancel() }
            guard !Task.isCancelled else { return }
            running = false
            scan = nil
            guard scanner.ignored == workspace.ignored else { return }
            switch result {
            case .success(let report):
                completed(report, background: true, ignoring: scanner.ignored)
                metrics.trends.measureFolders()
                metrics.health.notify("background", title: "TidyBeacon scan finished",
                    body: "Review your results in Assistant. No files were changed.", since: report.date)
            case .failure(let error):
                problem = error.localizedDescription
                retryAfter = .now + 3600
            }
        }
    }

    func revised(_ report: CareReport, ignoring rules: IgnoreList) {
        guard let index = summaries.firstIndex(where: { $0.date == report.date }) else { return }
        summaries[index] = CleanupSnapshot(report: report, background: summaries[index].background, ignoring: rules)
        saveSummaries()
    }

    private func saveSummaries() {
        if let data = try? JSONEncoder().encode(summaries) {
            defaults.set(data, forKey: "cleanupSummaries")
        }
    }

    func completed(_ report: CareReport, background: Bool, ignoring rules: IgnoreList) {
        let summary = CleanupSnapshot(report: report, background: background, ignoring: rules)
        summaries = [summary] + summaries.filter { $0.date != summary.date }.prefix(7)
        saveSummaries()
        pending = background ? report : nil
        lastScan = report.date
        scanAnchor = report.date
        retryAfter = nil
        problem = nil
        if !background { dismissReminder() }
    }

    func checkedVersions(_ report: UpdateCheck) {
        guard !report.catalogFailed, let catalog = report.sources[.catalog] else { return }
        pendingVersions = nil
        versionSources.record([.catalog: catalog], at: report.date, cadence: updateSchedule)
    }

    private func checkVersions(workspace: Workspace, metrics: Metrics) {
        let due = versionSources.due(at: .now)
        guard !due.isEmpty, updateSchedule != .off else { return }
        checkingSources = due
        checkingVersions = true
        let revision = UUID()
        versionRevision = revision
        scan = Task { [apps = workspace.applications, catalog = workspace.catalog, ignored = workspace.ignored,
                       excluding = ignoredUpdates, previous = scheduledReport,
                       offset = versionSources.records[.store]?.storeOffset] in
            let report = try? await UpdateCheck.scheduled(apps: apps, catalog: catalog, due: due,
                                                         previous: previous, excluding: excluding, ignoring: ignored,
                                                         storeOffset: offset)
            guard !Task.isCancelled, versionRevision == revision else { return }
            checkingVersions = false
            checkingSources = []
            scan = nil
            guard let report, ignored == workspace.ignored, ignored == IgnoreList(defaults: defaults) else {
                versionSources.postpone(due, at: .now)
                return
            }
            versionSources.record(report.sources, at: report.date, cadence: updateSchedule)
            scheduledReport = report
            // Never replace the report or selections under review.
            if workspace.updates == nil { workspace.updates = report }
            else { pendingVersions = report }
            let available = visible(report).rows.filter(\.available)
            let fresh = available.filter { $0.scheduledAt == report.date }
            if !fresh.isEmpty || versionProblem != nil {
                let changed = previous.map { prior in
                    fresh.contains { row in !prior.rows.contains { $0.id == row.id && $0.offeredVersion == row.offeredVersion } }
                } ?? false
                metrics.health.notify("versions", title: fresh.isEmpty ? "Scheduled update check incomplete" : "App updates available to review",
                    body: "Open App Updates in TidyBeacon. Nothing was installed.", since: report.date,
                    newOffer: changed, authorized: { [weak owner = self] in owner?.versionRevision == revision })
            } else if available.isEmpty, !report.rows.contains(where: { $0.storeLookup?.status == .waiting }),
                      var inbox = metrics.health.inbox {
                inbox.observe(.updates, active: false, helper: false, at: report.date)
                metrics.health.saveInbox(inbox)
            }
        }
    }

    func addWatch(_ url: URL, ignoring ignored: IgnoreList) -> String? {
        guard locations.count < 5 else { return "Remove a folder before adding another." }
        var existing = IgnoreList()
        for location in locations { existing.insert(location.folder.url) }
        guard !existing.overlaps(url) else { return "This folder overlaps a folder already being watched." }
        guard let folder = WatchedFolder(url, home: home, ignoring: ignored) else {
            return "Choose an accessible local folder inside your home, outside Downloads, Applications, Library, repositories, cloud storage and ignored locations."
        }
        resetMalwareCheck()
        locations.append(FolderCheck(folder: folder, since: .now, cursor: MalwareWatch.currentID))
        configureWatch(.folder(folder), enabled: true)
        return nil
    }

    func removeWatch(_ folder: WatchedFolder) {
        resetMalwareCheck()
        configureWatch(.folder(folder), enabled: false)
        locations.removeAll { $0.folder == folder }
    }

    func reconnectWatches(workspace: Workspace) {
        watchEngine = workspace.malware
        watchIgnored = workspace.ignored
        for action in enabledWatches { configureWatch(action, enabled: true) }
    }

    func retryProtection(workspace: Workspace) {
        guard !checkingMalware, !protection.refreshing else { return }
        retries[.quick] = nil
        reconnectWatches(workspace: workspace)
        settle?.cancel()
        settle = nil
        burstStart = nil
        performWatch?(false)
    }

    // Persist gaps separately from the last successful cursor until a complete catch-up.
    private func setGap(_ gap: Bool, for action: Check) {
        if gap { eventGap.insert(action) } else { eventGap.remove(action) }
        switch action {
        case .applications: defaults.set(gap, forKey: "applicationEventGap")
        case .downloads: defaults.set(gap, forKey: "downloadEventGap")
        case .folder(let folder):
            if let index = locations.firstIndex(where: { $0.folder == folder }) { locations[index].gap = gap }
        case .quick: break
        }
    }

    func watchStatus(_ folder: WatchedFolder? = nil, apps: Bool = false) -> String {
        let action = folder.map(Check.folder) ?? (apps ? .applications : .downloads)
        if !protection.ready { return "Paused until ClamAV and current signatures are available" }
        if retries[action] != nil { return "Paused · See details below" }
        let mode = watchUnavailable.contains(action) ? "Periodic checks only" :
            (eventGap.contains(action) ? "Missed events · Catch-up pending" : "Listening for changes")
        if let progress = watchBatches[coverageTarget(action)] {
            return "\(mode) · \(progress.checked) checked · More batches queued"
        }
        if changes[action] != nil { return "\(mode) · Queued" }
        guard let date = lastWatch[action], let summary = summariesByWatch[action] else { return mode }
        return "\(mode) · \(date.formatted()) · \(summary)"
    }

    private func discardProgress(_ action: Check, target: ProtectionCoverage.Target) {
        watchBatches[target] = nil
        batchEvents[action] = nil
        manualBatches[target] = nil
        // The helper also rechecks consent and the anchor on every run.
        handoffNotes[target] = nil
        try? helper.discardCheckpoint(target)
    }

    private func configureWatch(_ action: Check, enabled: Bool) {
        retries[action] = nil
        if action == .applications && !enabled { missedAppEvents = false }
        watchIDs[action] = nil
        watches[action] = nil
        if !enabled {
            discardProgress(action, target: coverageTarget(action))
            changes[action] = nil
            setGap(false, for: action)
        }
        lastWatch[action] = nil
        summariesByWatch[action] = nil
        watchUnavailable.remove(action)
        retryingDownload.remove(action)
        let saved: UInt64?
        let since: Date
        let gap: Bool
        var folder: WatchedFolder?
        if case .folder(let selected) = action {
            guard enabled, let location = locations.first(where: { $0.folder == selected }) else { return }
            guard selected.valid(home: home, ignoring: watchIgnored) else {
                discardProgress(action, target: selected.target)
                watchUnavailable.insert(action)
                retries[action] = (.now + 3600, "Folder unavailable, changed or ignored. Review access or reselect it.")
                return
            }
            folder = selected
            saved = location.cursor
            since = location.since
            gap = location.gap == true
        } else {
            let key = action == .applications ? "applicationEventCursor" : "downloadEventCursor"
            guard enabled else { defaults.removeObject(forKey: key); return }
            saved = (defaults.object(forKey: key) as? NSNumber)?.uint64Value
            since = action == .applications ? appsAnchor : downloadsAnchor
            gap = defaults.bool(forKey: action == .applications ? "applicationEventGap" : "downloadEventGap")
            if action == .downloads && watchIgnored.contains(home.appending(path: "Downloads")) {
                watchUnavailable.insert(action)
                retries[action] = (.distantFuture, "Downloads is on the Ignore List.")
                return
            }
        }
        guard let watchEngine else { return }
        let cursor = changes[action, default: .init()].resume(saved: saved, current: MalwareWatch.currentID,
                                                             since: since, gap: gap)
        if changes[action]?.missedEvents == true { setGap(true, for: action) }
        let id = UUID()
        watchIDs[action] = id
        watches[action] = MalwareWatch(scanner: watchEngine, apps: action == .applications, since: cursor,
                                       folder: folder, recursive: action == .downloads && recursiveDownloads) { [weak self] events in
            Task { @MainActor in
                guard let self, self.watchIDs[action] == id else { return }
                self.changes[action, default: .init()].merge(events)
                if self.changes[action]?.missedEvents == true && !self.eventGap.contains(action) {
                    self.setGap(true, for: action)
                }
                self.scheduleWatch()
            }
        }
        if watches[action] == nil { watchUnavailable.insert(action) }
        scheduleWatch()
    }

    private func catchUp() {
        nextStartup = .distantPast
        nextIntegrity = .distantPast
        guard !enabledWatches.isEmpty else { return }
        for action in enabledWatches {
            if watchUnavailable.contains(action), retries[action] == nil, !checkingMalware {
                configureWatch(action, enabled: true)
            } else if changes[action] == nil { changes[action] = .init() }
        }
        scheduleWatch()
    }

    private func scheduleWatch() {
        // Continuous writes in one scope must not starve the other.
        let start = burstStart ?? Date()
        burstStart = start
        let delay = max(0, min(3, 15 + start.timeIntervalSinceNow))
        settle?.cancel()
        settle = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled, let self else { return }
            burstStart = nil
            settle = nil
            performWatch?(true)
        }
    }

    private func pollMalware(workspace: Workspace, metrics: Metrics, eventsOnly: Bool) {
        guard !workspace.locked, scan == nil, !protection.refreshing, !MalwareScanner.running, !helper.isChecking else { return }
        let now = Date()
        guard protection.ready else {
            if !enabledWatches.isEmpty || (nextMalware ?? .distantFuture) <= now {
                metrics.health.notify("malwareUnavailable", title: "Background protection paused",
                    body: "Open Malware Scan to check ClamAV and update signatures.", since: now)
            }
            return
        }
        var scopes = [(Check, MalwareScope)]()
        if !eventsOnly, let nextMalware, nextMalware <= now { scopes.append((.quick, .quick)) }
        if settle == nil {
            for action in enabledWatches {
                guard now >= (retries[action]?.until ?? .distantPast) else { continue }
                if changes[action] == nil {
                    guard !eventsOnly else { continue }
                    // Avoid rewalking idle directory trees every minute.
                    if case .folder = action, watchBatches[coverageTarget(action)] == nil,
                       let last = lastWatch[action], now.timeIntervalSince(last) < 900 { continue }
                }
                if watchUnavailable.contains(action), retries[action] != nil {
                    retries[action] = nil
                    configureWatch(action, enabled: true)
                    if retries[action] != nil { continue }
                }
                switch action {
                case .downloads:
                    if workspace.ignored.contains(home.appending(path: "Downloads")) { continue }
                    scopes.append((action, .downloads(since: downloadsAnchor, recursive: recursiveDownloads)))
                case .applications: scopes.append((action, .applications(since: appsAnchor)))
                case .folder(let folder):
                    if let location = locations.first(where: { $0.folder == folder }) {
                        scopes.append((action, .watched(folder, since: location.since)))
                    }
                case .quick: break
                }
            }
        }
        if !scopes.isEmpty {
            func rank(_ action: Check) -> Int {
                let target = coverageTarget(action)
                return ProtectionCoverage.priority(latestCoverage(target, at: now), gap: eventGap.contains(action),
                    changes: changes[action]?.pending == true, continuing: watchBatches[target] != nil)
            }
            // Order only already-due checks. Never bypass backoff or add a location.
            scopes.sort { rank($0.0) < rank($1.0) }
            checkMalware(scopes, workspace: workspace, metrics: metrics)
        }
    }

    private func saveCursor(_ id: UInt64, for action: Check) {
        guard id > 0 else { return }
        switch action {
        case .downloads: defaults.set(NSNumber(value: id), forKey: "downloadEventCursor")
        case .applications: defaults.set(NSNumber(value: id), forKey: "applicationEventCursor")
        case .folder(let folder):
            if let index = locations.firstIndex(where: { $0.folder == folder }) { locations[index].cursor = id }
        case .quick: break
        }
    }

    func resetMalwareCheck() {
        if checkingMalware { interrupt() }
        retries = retries.filter { watchUnavailable.contains($0.key) }
    }

    private var retryingDownload: Set<Check> = []

    private func checkMalware(_ scopes: [(Check, MalwareScope)], workspace: Workspace, metrics: Metrics) {
        checkingMalware = true
        let ignored = workspace.ignored
        scan = Task {
            for (action, scope) in scopes {
                guard !Task.isCancelled else { return }
                currentWatch = action
                let target = coverageTarget(action)
                protection.coverage.record(target, .interrupted)
                let started = Date()
                let through = MalwareWatch.currentID
                let batch = changes[action] ?? .init()
                handoffNotes[target] = nil
                var shared: BackgroundProtection.Handoff?
                do {
                    if action != .quick && action != .applications {
                        shared = try helper.handoff(for: scope, scanner: workspace.malware, ignoring: ignored, now: started)
                    }
                } catch { handoffNotes[target] = "Shared progress unavailable. Using local checks." }
                let effective = shared?.scope ?? scope
                let cursor = shared == nil ? watchBatches[target] : shared?.batch
                if let shared {
                    handoffNotes[target] = shared.restarts >= 2 ? "Repeated restarts. Check access or choose a smaller location."
                        : shared.batch.map { "Continuing shared check · \($0.checked) checked · \($0.skipped) skipped" }
                }
                let job = Task.detached(priority: .utility) { [engine = workspace.malware] in
                    try engine.scan(effective, ignoring: ignored, changes: batch, resuming: cursor, started: started)
                }
                let result = await withTaskCancellationHandler { await job.result } onCancel: { job.cancel() }
                guard !Task.isCancelled else { return }
                guard ignored == workspace.ignored, coverageTargets.contains(target) else { break }
                switch result {
                case .success(let report):
                    protection.coverage.record(target, report: report)
                    lastWatch[action] = started
                    let reasons = MalwareReport.Skip.allCases.compactMap { reason in
                        report.skipCounts[reason].map { "\(reason.rawValue) · \($0)" }
                    }
                    summariesByWatch[action] = ([report.summary] + reasons).joined(separator: "\n")
                    let resumed = cursor != nil && cursor?.started == report.scanStarted
                    let events = resumed ? batchEvents[action] : (changes: batch, through: through)
                    if let shared {
                        do {
                            try helper.finish(shared, report: report, started: started)
                            if let next = report.continuation {
                                if shared.restarts < 2 {
                                    handoffNotes[target] = "Shared progress · \(next.checked) checked · \(next.skipped) skipped · More batches pending"
                                }
                            } else if !report.needsRetry && !report.retriesUnfinished {
                                handoffNotes[target] = nil
                            }
                        } catch { handoffNotes[target] = "Progress changed. The next check may repeat work." }
                    }
                    if report.needsRetry {
                        watchBatches[target] = nil
                        batchEvents[action] = nil
                        retries[action] = (.now + 3600, report.truncated ? "Scan limit reached. Choose a smaller folder." : "Incomplete scan.")
                    } else if let next = report.continuation {
                        watchBatches[target] = next
                        batchEvents[action] = events
                        retries[action] = nil
                    } else if report.retriesUnfinished {
                        // Back off without advancing past an unfinished download.
                        watchBatches[target] = nil
                        batchEvents[action] = nil
                        let delay: TimeInterval = retryingDownload.insert(action).inserted ? 60 : 900
                        retries[action] = (.now + delay, "Waiting for a download to finish.")
                    } else {
                        let watermark = report.scanStarted ?? started
                        retryingDownload.remove(action)
                        retries[action] = nil
                        watchBatches[target] = nil
                        batchEvents[action] = nil
                        if let events {
                            let captured = events.changes
                            saveCursor(captured.missedEvents ? events.through : captured.latestID, for: action)
                            changes[action]?.acknowledge(through: captured.latestID, scanned: captured)
                            if action == .applications && captured.missedEvents { missedAppEvents = true }
                            if eventGap.contains(action), changes[action]?.missedEvents != true { setGap(false, for: action) }
                        }
                        if changes[action]?.pending == false { changes[action] = nil }
                        switch action {
                        case .quick: malwareAnchor = watermark
                        case .applications: appsAnchor = watermark
                        case .downloads: downloadsAnchor = watermark
                        case .folder(let folder):
                            if let index = locations.firstIndex(where: { $0.folder == folder }) { locations[index].since = watermark }
                        }
                    }
                    if action != .quick, report.checked == 0, !report.needsRetry, cursor == nil, report.continuation == nil { continue }
                    let fresh = report.newFindings(comparedTo: workspace.detections)
                    workspace.acceptMalware(report)
                    if !fresh.isEmpty {
                        let canQuarantine = fresh.contains {
                            $0.file != nil && $0.id.deletingLastPathComponent().path == home.appending(path: "Downloads").path
                        }
                        metrics.health.notify("malware", title: "ClamAV flagged \(fresh.count) · \(ProtectionHistory.Action(scope).rawValue)",
                            body: canQuarantine ? "Don’t open flagged files. Review quarantine options in Malware Scan."
                                                 : "Don’t open flagged items. Review findings in Malware Scan.", since: started)
                    }
                case .failure(let error):
                    protection.coverage.record(target, .failed)
                    protection.history.record(.init(scope), failed: true)
                    if case .folder(let folder) = action, !folder.valid(home: home, ignoring: ignored) {
                        discardProgress(action, target: target)
                        watches[action] = nil
                        watchIDs[action] = nil
                        watchUnavailable.insert(action)
                        retries[action] = (.now + 3600, "Folder unavailable, changed or ignored. Review access or reselect it.")
                    } else {
                        retries[action] = (.now + 3600, error.localizedDescription)
                    }
                    metrics.health.notify("malwareUnavailable", title: "Malware scan unavailable",
                        body: "Open Malware Scan to review access, the engine and signatures.", since: started)
                }
            }
            currentWatch = nil
            checkingMalware = false
            scan = nil
            // The debounce timer may have fired while another folder was still scanning.
            if settle == nil && changes.contains(where: {
                $0.value.pending && retries[$0.key] == nil && watchBatches[coverageTarget($0.key)] == nil
            }) {
                scheduleWatch()
            }
        }
    }

    func interrupt() {
        guard scan != nil else { return }
        scan?.cancel()
        scan = nil
        if checkingStartup { checkingStartup = false; return }
        if checkingIntegrity { checkingIntegrity = false; return }
        if checkingMalware {
            currentWatch = nil
            checkingMalware = false
            return
        }
        if checkingVersions {
            checkingVersions = false
            versionSources.postpone(checkingSources, at: .now)
            checkingSources = []
            return
        }
        running = false
        retryAfter = .now + 3600
    }

    func invalidate() {
        interrupt()
        pending = nil
        resetVersionRequests()
    }

    func review(in workspace: Workspace) {
        guard let pending, !workspace.locked, workspace.selectedTaskCount == 0 else { return }
        self.pending = nil
        workspace.accept(pending, background: true)
        workspace.showResults(.overview)
        dismissReminder()
    }
}

extension Maintenance {
    private func coverageTarget(_ action: Check) -> ProtectionCoverage.Target {
        switch action {
        case .quick: .quick
        case .downloads: recursiveDownloads ? .nestedDownloads : .downloads
        case .applications: .applications
        case .folder(let folder): folder.target
        }
    }

    var coverageTargets: [ProtectionCoverage.Target] {
        (monitorIntegrity ? [.integrity] : []) + (malwareSchedule == .off ? [] : [.quick]) +
            enabledWatches.map(coverageTarget)
    }

    func coverageTitle(_ target: ProtectionCoverage.Target) -> String {
        if let folder = watchedFolders.first(where: { $0.target == target }) { return shortPath(folder.url) }
        return target.title
    }

    private func latestCoverage(_ target: ProtectionCoverage.Target, at now: Date) -> ProtectionCoverage.Entry? {
        let local = protection.coverage.entries(at: now)
        let remote = helperStatus?.compatible == true ? helperStatus?.coverage?.entries(at: now) ?? [] : []
        return (local + remote).filter { $0.target == target && $0.date <= now }.max { $0.date < $1.date }
    }

    func coverageState(_ target: ProtectionCoverage.Target, at now: Date) -> ProtectionCoverage.State {
        let latest = latestCoverage(target, at: now)
        let action = ([Check.quick] + enabledWatches).first { coverageTarget($0) == target }
        let integrity = target == .integrity
        let queued = manualBatches[target] != nil || watchBatches[target] != nil
        let gap = integrity ? (integrityProblem != nil || integrityEventsUnavailable) :
            action.map { eventGap.contains($0) || watchUnavailable.contains($0) || retries[$0] != nil ||
                ($0 == .applications && missedAppEvents) } ?? false
        var due: Date?
        if integrity { due = nextIntegrity }
        else if action == .quick { due = nextMalware }
        else if let action {
            let interval: TimeInterval = if case .folder = action { 900 } else { 60 }
            due = (lastWatch[action] ?? latest?.date).map { $0 + interval }
        }
        return .assess(enabled: coverageTargets.contains(target),
            checking: integrity ? checkingIntegrity : action != nil && currentWatch == action,
            available: integrity ? !integrityUnreadable : protection.ready && !protection.testFailed,
            gap: gap, queued: queued || action.flatMap { changes[$0] }?.pending == true,
            overdue: due.map { $0 != .distantPast && now.timeIntervalSince($0) > 60 } ?? false,
            latest: latest?.outcome)
    }

    var menuCoverage: String? {
        let targets = coverageTargets
        guard !targets.isEmpty else { return "Optional monitoring off" }
        let now = Date()
        let malware = targets.filter { $0 != .integrity }.map { coverageState($0, at: now) }
        let active = malware.filter { $0 == .active }.count
        let checks = malware.isEmpty ? "Malware monitoring off" : "Malware · \(active)/\(malware.count) active"
        let integrity = coverageState(.integrity, at: now).rawValue
        return "\(checks) · Integrity \(integrity)"
    }

    func coverageTiming(_ target: ProtectionCoverage.Target, at now: Date) -> (next: String, issue: String?, active: Bool) {
        func expected(_ date: Date?) -> String {
            guard let date, date != .distantPast else { return "When idle" }
            if date <= now { return now.timeIntervalSince(date) > 60 ? "Overdue · waiting for idle time" : "Due when idle" }
            return date.formatted(date: .abbreviated, time: .standard)
        }
        if target == .integrity {
            let issue = integrityProblem ?? (integrityEventsUnavailable ? "File events unavailable. Periodic checks only." : nil)
            return (integrityUnreadable ? "Paused" : expected(nextIntegrity), issue, checkingIntegrity)
        }
        guard let action = ([Check.quick] + enabledWatches).first(where: { coverageTarget($0) == target }) else {
            return ("Off", nil, false)
        }
        if let reason = ProtectionCoverage.Outcome.engineIssue(installed: protection.installed, signatures: protection.signatures) {
            return ("Paused", reason.message, false)
        }
        if let retry = retries[action] {
            return (retry.until == .distantFuture ? "Paused" : expected(retry.until), retry.message, currentWatch == action)
        }
        if action == .quick { return (expected(nextMalware), nil, currentWatch == action) }
        let issue: String?
        if watchUnavailable.contains(action) { issue = "File events unavailable. Periodic checks only." }
        else if eventGap.contains(action) { issue = "Missed events. Catch-up pending." }
        else if action == .applications && missedAppEvents { issue = "Missed app events. Rescan to include older app files." }
        else { issue = nil }
        if watchBatches[target] != nil { return ("Next batch when idle", issue, currentWatch == action) }
        let interval: TimeInterval = if case .folder = action { 900 } else { 60 }
        let next = changes[action] == nil ? expected(lastWatch[action].map { $0 + interval }) : "Queued when idle"
        return (next, issue, currentWatch == action)
    }

    var coverageBusy: Bool { running || checkingVersions || checkingStartup || checkingIntegrity || checkingMalware || protection.refreshing }

    func rescan(_ target: ProtectionCoverage.Target, workspace: Workspace) {
        guard !workspace.locked, !coverageBusy, !helper.isChecking, coverageTargets.contains(target),
              workspace.ignored == IgnoreList(defaults: defaults) else {
            workspace.error = "Monitoring settings changed or another check is running. Review settings and retry."
            return
        }
        if target == .integrity {
            guard canRefreshIntegrity else {
                workspace.error = "Check App Integrity history and retry when the current check finishes."
                return
            }
            pollIntegrity(workspace, force: true)
            return
        }
        protection.inspect(workspace.malware)
        guard protection.ready, !MalwareScanner.running else {
            workspace.error = "Check ClamAV availability and signatures, then retry."
            return
        }
        guard let scope = workspace.malware.rescanScope(target, enabled: Set(coverageTargets),
            folders: watchedFolders, ignoring: workspace.ignored) else {
            protection.coverage.record(target, .invalidFolder)
            workspace.error = ProtectionCoverage.Outcome.invalidFolder.message
            return
        }
        let alert = helperStatus?.reviews.first { $0.target == target && $0.state != .resolved }
        let cursor = manualBatches[target].flatMap { $0.started >= (alert?.date ?? .distantPast) ? $0 : nil }
        workspace.scanMalware(scope, resuming: cursor, reviewing: alert, monitoring: true)
    }

    func completedRescan(_ target: ProtectionCoverage.Target, report: MalwareReport) {
        protection.coverage.record(target, report: report)
        manualBatches[target] = coverageTargets.contains(target) && !report.needsRetry ? report.continuation : nil
        if target == .applications, !report.partial { missedAppEvents = false }
    }

    func recordReview(_ alert: BackgroundProtection.Alert, report: MalwareReport, workspace: Workspace) {
        defer { helperStatus = helper.status }
        do {
            try helper.review(alert, report: report, scanner: workspace.malware, ignoring: workspace.ignored,
                              enabled: Set(coverageTargets))
        } catch {
            workspace.error = "Couldn’t update the helper alert. Refresh its status and recheck this location."
        }
    }

    func clearCoverage() throws {
        guard !coverageBusy, !helper.isChecking else { throw CocoaError(.fileLocking) }
        try helper.clearCoverage()
        helperStatus = helper.status
        protection.coverage = ProtectionCoverage()
    }
}
