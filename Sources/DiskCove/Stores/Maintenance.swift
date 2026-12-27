import Combine
import SwiftUI
import CoveCore

@MainActor @Observable
final class Maintenance {
    private let defaults: UserDefaults
    @ObservationIgnored private var timer: Task<Void, Never>?
    @ObservationIgnored private var scan: Task<Void, Never>?
    private(set) var running = false
    private(set) var pending: CareReport?
    private(set) var summaries: [CleanupSnapshot]
    var cleanupGoal: Int64?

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
    private typealias Check = ProtectionHistory.Action
    @ObservationIgnored private var watches: [Check: MalwareWatch] = [:]
    @ObservationIgnored private var watchIDs: [Check: UUID] = [:]
    @ObservationIgnored private var watchEngine: MalwareScanner?
    @ObservationIgnored private var wake: AnyCancellable?
    @ObservationIgnored private var settle: Task<Void, Never>?
    @ObservationIgnored private var burstStart: Date?
    @ObservationIgnored private var performWatch: (() -> Void)?
    private var changes: [Check: MalwareChanges] = [:]
    private var watchUnavailable: Set<Check> = []
    private var eventGap: Set<Check> = []
    var watchQueued: Bool { changes.values.contains(where: \.pending) }
    var watchWarning: String? {
        if !watchUnavailable.isEmpty {
            return "File events unavailable. Periodic checks while idle can miss changes."
        }
        if !eventGap.isEmpty {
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
            configureWatch(.applications, enabled: watchApps)
        }
    }
    var malware: Bool { didSet { defaults.set(malware, forKey: "careMalware") } }
    private(set) var checkingMalware = false
    private var retries: [ProtectionHistory.Action: (until: Date, message: String)] = [:]
    var malwareProblem: String? {
        guard !retries.isEmpty else { return nil }
        return retries.map { "\($0.key.rawValue) · \($0.value.message) Retry after \($0.value.until.formatted())." }
            .sorted().joined(separator: "\n")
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
    var watchDownloads: Bool {
        didSet {
            resetMalwareCheck()
            downloadsAnchor = .now
            defaults.set(watchDownloads, forKey: "malwareDownloads")
            configureWatch(.downloads, enabled: watchDownloads)
        }
    }
    var nextMalware: Date? { malwareSchedule.next(after: malwareAnchor).map { max($0, retries[.quick]?.until ?? .distantPast) } }
    private var versionAnchor: Date? {
        didSet { defaults.set(versionAnchor, forKey: "versionAnchor") }
    }
    private var versionRetry: Date?
    private(set) var versionProblem: String?
    private(set) var checkingVersions = false
    var pendingVersions: UpdateCheck?
    var ignoredUpdates: Set<String> {
        didSet { defaults.set(ignoredUpdates.sorted(), forKey: "ignoredUpdates") }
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
            if checkingVersions { interrupt() }
            versionAnchor = updateSchedule == .off ? nil : .now
            versionRetry = nil
            versionProblem = nil
            defaults.set(updateSchedule.rawValue, forKey: "versionCadence")
        }
    }
    var nextUpdate: Date? { updateSchedule.next(after: versionAnchor).map { max($0, versionRetry ?? .distantPast) } }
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
    var compareImages: Bool { didSet { defaults.set(compareImages, forKey: "smartImages") } }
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
        protection = Protection(defaults: defaults)
        deep = defaults.bool(forKey: "careDeep")
        trash = defaults.bool(forKey: "careTrash")
        watchApps = defaults.bool(forKey: "malwareApps")
        appsAnchor = defaults.object(forKey: "appsAnchor") as? Date ?? .now
        self.home = home
        folders = (defaults.stringArray(forKey: "smartFolders") ?? [home.appending(path: "Downloads").path])
            .filter { $0.hasPrefix("/") && !$0.contains("\0") }
            .map { URL(filePath: $0, directoryHint: .isDirectory) }
        compareImages = defaults.bool(forKey: "smartImages")
        malware = defaults.bool(forKey: "careMalware")
        malwareAnchor = defaults.object(forKey: "malwareAnchor") as? Date ?? .now
        downloadsAnchor = defaults.object(forKey: "downloadsAnchor") as? Date ?? .now
        malwareSchedule = Cadence(rawValue: defaults.string(forKey: "malwareCadence") ?? "") ?? .off
        watchDownloads = defaults.bool(forKey: "malwareDownloads")
        mail = defaults.bool(forKey: "careMail")
        updates = defaults.bool(forKey: "careUpdates")
        deferredUpdates = defaults.data(forKey: "deferredUpdates").flatMap {
            try? JSONDecoder().decode([String: UpdateDeferral].self, from: $0)
        } ?? [:]
        ignoredUpdates = Set(defaults.stringArray(forKey: "ignoredUpdates") ?? [])
        updateSchedule = Cadence(rawValue: defaults.string(forKey: "versionCadence") ?? "") ?? .off
        versionAnchor = defaults.object(forKey: "versionAnchor") as? Date ?? .now
        signatures = !defaults.bool(forKey: "skipSignatures")
        schedule = Cadence(rawValue: defaults.string(forKey: "backgroundCadence") ?? "") ?? .off
        trashReminders = defaults.bool(forKey: "trashReminders")
        reminders = Cadence(rawValue: defaults.string(forKey: "reminderCadence") ?? "") ?? .off
        scanAnchor = defaults.object(forKey: "backgroundAnchor") as? Date
        reminderAnchor = defaults.object(forKey: "reminderAnchor") as? Date
        lastScan = defaults.object(forKey: "lastSmartScan") as? Date
    }

    func options(background: Bool) -> CareOptions {
        CareOptions(includeMail: !background && mail, includeUpdates: !background && updates, includeIntegrity: signatures,
                    includeMalware: !background && malware,
                    fileFolders: background ? folders.filter { $0.path == home.appending(path: "Downloads").path } : folders,
                    includeSimilar: !background && compareImages)
    }

    func start(workspace: Workspace, metrics: Metrics) {
        guard timer == nil else { return }
        watchEngine = workspace.malware
        performWatch = { [weak self, weak workspace, weak metrics] in
            guard let self, let workspace, let metrics else { return }
            pollMalware(workspace: workspace, metrics: metrics, eventsOnly: true)
        }
        if watchDownloads { configureWatch(.downloads, enabled: true) }
        if watchApps { configureWatch(.applications, enabled: true) }
        wake = NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didWakeNotification)
            .sink { [weak self] _ in
                Task { @MainActor in self?.catchUp() }
            }
        catchUp()
        timer = Task { [weak self, weak workspace, weak metrics] in
            while !Task.isCancelled {
                guard let self, let workspace, let metrics else { return }
                if !workspace.locked {
                    if scan == nil { protection.updateIfDue(workspace: workspace, metrics: metrics) }
                    if schedule.due(since: scanAnchor, now: .now, retryAfter: retryAfter) && scan == nil {
                        run(workspace: workspace, metrics: metrics)
                    } else if updateSchedule.due(since: versionAnchor, now: .now, retryAfter: versionRetry) && scan == nil {
                        checkVersions(workspace: workspace, metrics: metrics)
                    } else if scan == nil, !protection.refreshing {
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
        guard !report.catalogFailed else { return }
        pendingVersions = nil
        versionAnchor = report.date
        versionRetry = nil
        versionProblem = nil
    }

    private func checkVersions(workspace: Workspace, metrics: Metrics) {
        checkingVersions = true
        scan = Task { [apps = workspace.applications, catalog = workspace.catalog] in
            let report = try? await UpdateCheck.run(apps: apps, catalog: catalog, brew: nil) { _, _ in }
            guard !Task.isCancelled else { return }
            checkingVersions = false
            scan = nil
            guard let report, !report.catalogFailed else {
                versionProblem = "Scheduled check failed. TidyBeacon will retry in an hour."
                versionRetry = .now + 3600
                return
            }
            checkedVersions(report)
            // Never replace a reviewed Homebrew selection with a catalog-only result.
            if workspace.updates == nil { workspace.updates = report }
            else { pendingVersions = report }
            if visible(report).rows.contains(where: \.available) {
                metrics.health.notify("versions", title: "App updates available to review",
                    body: "Open App Updates in TidyBeacon. Nothing was installed.", since: report.date)
            }
        }
    }

    private func cursorKey(_ action: Check) -> String {
        action == .applications ? "applicationEventCursor" : "downloadEventCursor"
    }

    private func configureWatch(_ action: Check, enabled: Bool) {
        watchIDs[action] = nil
        watches[action] = nil
        changes[action] = nil
        watchUnavailable.remove(action)
        eventGap.remove(action)
        let key = cursorKey(action)
        guard enabled else { defaults.removeObject(forKey: key); return }
        guard let watchEngine else { return }
        let current = MalwareWatch.currentID
        let saved = (defaults.object(forKey: key) as? NSNumber)?.uint64Value
        let cursor = saved.flatMap { $0 > 0 && $0 <= current ? $0 : nil } ?? current
        if saved != nil && saved != cursor { eventGap.insert(action) }
        defaults.set(NSNumber(value: cursor), forKey: key)
        let id = UUID()
        watchIDs[action] = id
        watches[action] = MalwareWatch(scanner: watchEngine, apps: action == .applications, since: cursor) { [weak self] events in
            Task { @MainActor in
                guard let self, self.watchIDs[action] == id else { return }
                self.changes[action, default: .init()].merge(events)
                if self.changes[action]?.missedEvents == true { self.eventGap.insert(action) }
                self.scheduleWatch()
            }
        }
        if watches[action] == nil { watchUnavailable.insert(action) }
    }

    private func catchUp() {
        guard watchDownloads || watchApps else { return }
        // Keep event hints already delivered, including changes within an existing bundle.
        if watchDownloads, changes[.downloads] == nil { changes[.downloads] = .init() }
        if watchApps, changes[.applications] == nil { changes[.applications] = .init() }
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
            performWatch?()
        }
    }

    private func pollMalware(workspace: Workspace, metrics: Metrics, eventsOnly: Bool) {
        guard !workspace.locked, scan == nil, !protection.refreshing, !MalwareScanner.running else { return }
        let now = Date()
        var scopes = [MalwareScope]()
        if !eventsOnly, let nextMalware, nextMalware <= now {
            scopes.append(.quick)
        } else if watchDownloads, settle == nil, (!eventsOnly || changes[.downloads] != nil),
                  now >= (retries[.downloads]?.until ?? .distantPast) {
            scopes.append(.downloads(since: downloadsAnchor))
        }
        if watchApps, settle == nil, (!eventsOnly || changes[.applications] != nil),
           now >= (retries[.applications]?.until ?? .distantPast) {
            scopes.append(.applications(since: appsAnchor))
        }
        if !scopes.isEmpty { checkMalware(scopes, workspace: workspace, metrics: metrics) }
    }

    private func acknowledge(_ action: Check, through id: UInt64) {
        guard var pending = changes[action] else { return }
        if id > 0 { defaults.set(NSNumber(value: id), forKey: cursorKey(action)) }
        pending.acknowledge(through: id)
        changes[action] = pending.pending ? pending : nil
    }

    func resetMalwareCheck() {
        if checkingMalware { interrupt() }
        retries.removeAll()
    }

    private func checkMalware(_ scopes: [MalwareScope], workspace: Workspace, metrics: Metrics) {
        checkingMalware = true
        let ignored = workspace.ignored
        scan = Task {
            for scope in scopes {
                guard !Task.isCancelled else { return }
                let started = Date()
                let action = ProtectionHistory.Action(scope)
                let source: Check = action == .quick ? .downloads : action
                let batch = changes[source] ?? .init()
                let job = Task.detached(priority: .utility) { [engine = workspace.malware] in
                    try engine.scan(scope, ignoring: ignored, changes: batch)
                }
                let result = await withTaskCancellationHandler { await job.result } onCancel: { job.cancel() }
                guard !Task.isCancelled else { return }
                guard ignored == workspace.ignored else { break }
                switch result {
                case .success(let report):
                    if report.needsRetry {
                        retries[action] = (.now + 3600, "Incomplete scan.")
                    } else {
                        retries[action] = nil
                        acknowledge(source, through: batch.latestID)
                        switch scope {
                        case .quick:
                            malwareAnchor = started
                            downloadsAnchor = started
                            retries[.downloads] = nil
                        case .applications: appsAnchor = started
                        case .downloads: downloadsAnchor = started
                        default: break
                        }
                    }
                    if action != .quick, report.checked == 0, !report.partial { continue }
                    workspace.acceptMalware(report)
                    if !report.findings.isEmpty {
                        let canQuarantine = report.findings.contains {
                            $0.file != nil && $0.id.deletingLastPathComponent().path == home.appending(path: "Downloads").path
                        }
                        metrics.health.notify("malware", title: "ClamAV flagged \(report.findings.count) · \(scope.title)",
                            body: canQuarantine ? "Don’t open flagged files. Review quarantine options in Malware Scan."
                                                 : "Don’t open flagged items. Review findings in Malware Scan.", since: started)
                    }
                case .failure(let error):
                    protection.history.record(action, failed: true)
                    retries[action] = (.now + 3600, error.localizedDescription)
                    metrics.health.notify("malwareUnavailable", title: "Malware scan unavailable",
                        body: "Open Malware Scan to check the engine and signatures.", since: started)
                }
            }
            checkingMalware = false
            scan = nil
        }
    }

    func interrupt() {
        guard scan != nil else { return }
        scan?.cancel()
        scan = nil
        if checkingMalware {
            checkingMalware = false
            return
        }
        if checkingVersions {
            checkingVersions = false
            versionRetry = .now + 3600
            return
        }
        running = false
        retryAfter = .now + 3600
    }

    func invalidate() {
        interrupt()
        pending = nil
        pendingVersions = nil
    }

    func review(in workspace: Workspace) {
        guard let pending, !workspace.locked, workspace.selectedTaskCount == 0 else { return }
        self.pending = nil
        workspace.accept(pending, background: true)
        workspace.showResults(.overview)
        dismissReminder()
    }
}
