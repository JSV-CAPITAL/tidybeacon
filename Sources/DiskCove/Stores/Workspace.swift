import SwiftUI
import CoveCore
import os

@MainActor @Observable
final class Workspace {
    var page = Page.overview {
        didSet {
            if oldValue == .developer && page != .developer { showingDocker = false }
            if oldValue != page { reviewTool = nil }
        }
    }
    var showingDocker = false
    var explorerSelection = ExplorerSelection()
    var exploration: SpaceInventory? {
        didSet { if exploration == nil { explorerSelection = ExplorerSelection() } }
    }
    let removals = AppRemovalWatch()
    var monitorTab = MonitorTab.system
    var reports: [Page: Report] = [:]
    var picks: [Page: [URL: Int64]] = [:]
    let maintenance = Maintenance()
    var reviewTool: CareTool?
    var smart: SmartReport? { care?.smart }
    var care: CareReport? {
        didSet { clearTaskSelection() }
    }
    let trashInventory = TrashInventory()
    private(set) var trashRevision = 0
    var includeStore = false
    var includePublishers = false
    var systemUpdates: SystemUpdateReport?
    var updates: UpdateCheck? {
        didSet { if oldValue?.date != updates?.date { selectedUpgrades.removeAll() } }
    }
    var selectedUpgrades = Set<String>()
    var selectedHelpers = Set<URL>()
    var refreshDefinitions = false
    var lastRun: CareOutcome?
    var visibleUpdates: UpdateCheck? { updates?.excluding(maintenance.ignoredUpdates) }

    func checks(for report: CareReport) -> [CareCheck] {
        guard let versions = report.updates else { return report.checks }
        let current = CareCheck.updates(versions.excluding(maintenance.ignoredUpdates), enabled: true)
        return report.checks.map { $0.id == .updates ? current : $0 }
    }
    var cloudReport: CloudReport?
    var integrityReport: IntegrityReport?
    var malware = MalwareScanner()
    let quarantine = Quarantine()
    private(set) var malwareReport: MalwareReport?
    private(set) var detections: [MalwareFinding] = []
    var protectionNotice: String?
    var privacySearch = ""
    var includeBrew = false {
        didSet {
            if !includeBrew { selectedUpgrades.removeAll() }
            if !includeBrew, updates?.rows.contains(where: { $0.upgrade != nil }) == true { updates = nil }
        }
    }
    var careCategory = CareCategory.cleanup
    var showingSuggestions = false
    var confirmingRescan = false
    var showingSummary = false
    var showingGuide = !UserDefaults.standard.bool(forKey: "hasSeenGuide")
    var lastOutcome: CleanupOutcome?
    private var diskBefore: Disk?
    var pendingReview: Report?
    var plan: TrashPlan?
    var toolRequest: ToolRequest?
    private(set) var history: ActivityHistory?
    private var loadingHistory: Task<ActivityHistory, Never>?
    private(set) var scanner: CoveCore.Scanner
    var ignored: IgnoreList { scanner.ignored }
    let applications: Applications
    let leftovers: Leftovers
    let brew: BrewUpdates
    let catalog: AppCatalog
    let advanced = AdvancedStorage()
    let xcode: XcodeStorage
    let docker: DockerStorage
    let cloud: CloudStorage
    let startup: StartupItems
    let browsers: BrowserStorage
    let models: AIStorage
    let mail: MailDownloads
    let integrity: AppIntegrity
    let privacy: AppPrivacy

    init(scanner: CoveCore.Scanner = CoveCore.Scanner(), applications: Applications = Applications(), xcode: XcodeStorage = XcodeStorage(),
         docker: DockerStorage = DockerStorage(), leftovers: Leftovers = Leftovers(),
         brew: BrewUpdates = BrewUpdates(), catalog: AppCatalog = AppCatalog(),
         cloud: CloudStorage = CloudStorage(), startup: StartupItems = StartupItems(),
         browsers: BrowserStorage = BrowserStorage(), models: AIStorage = AIStorage(), mail: MailDownloads = MailDownloads(),
         integrity: AppIntegrity = AppIntegrity(), privacy: AppPrivacy? = nil) {
        self.scanner = scanner
        self.applications = applications
        self.leftovers = leftovers
        self.brew = brew
        self.catalog = catalog
        self.xcode = xcode
        self.docker = docker
        self.cloud = cloud
        self.startup = startup
        self.browsers = browsers
        self.models = models
        self.mail = mail
        self.integrity = integrity
        self.privacy = privacy ?? AppPrivacy(applications: applications)
        self.scanner.ignored = IgnoreList(defaults: .standard)
        maintenance.protection.inspect(malware)
        Task { await loadHistory() }
    }

    private func loadHistory() async {
        guard history == nil else { return }
        let task = loadingHistory ?? Task.detached { await ActivityHistory.load() }
        loadingHistory = task
        let loaded = await task.value
        if history == nil { history = loaded }
        loadingHistory = nil
    }

    func clearHistory() {
        guard !locked, let history else { return }
        beginOperation("Clearing history")
        Task {
            do {
                self.history = try await history.cleared()
                lastOutcome = nil
                lastRun = nil
                trashRevision += 1
            }
            catch { self.error = "Couldn’t clear history. Check access to Application Support or reopen DiskCove if the history changed." }
            moving = false
            startedAt = nil
        }
    }

    func closeGuide() {
        UserDefaults.standard.set(true, forKey: "hasSeenGuide")
        showingGuide = false
    }

    struct ScanNotice: Identifiable {
        let id = UUID()
        let page: Page
        let cancelled: Bool
    }
    var scanNotice: ScanNotice?
    private(set) var startedAt: Date?
    private(set) var moveTotal: Int?
    private(set) var operationStop: OSAllocatedUnfairLock<Bool>?
    private(set) var updatingApps = false
    private(set) var runningTasks = false
    private(set) var permanentlyDeleting = false
    var error: String?
    var phase = ""
    var count = 0
    var busy: Page?
    var moving = false
    private var scanTask: Task<Void, Never>?
    private var token: UUID?
    var scanning: Bool { busy != nil }
    var reviewing: Bool { plan != nil || toolRequest != nil || showingGuide || pendingReview != nil }
    var locked: Bool { moving || scanning || reviewing }

    func updateIgnoreList(_ urls: [URL], remove: Bool = false) {
        guard !locked, rulesAreCurrent() else { return }
        var next = ignored
        for url in urls {
            if remove { next.remove(url) } else { next.insert(url) }
        }
        guard next != ignored else { return }
        next.save(to: .standard)
        scanNotice = nil
        scanner.ignored = next
        detections.removeAll { next.contains($0.id) }
        malwareReport = nil
        exploration = nil
        care = nil
        maintenance.invalidate()
        showingSummary = false
        cloudReport = nil
        if remove {
            reports.removeAll()
            picks.removeAll()
        } else {
            // Discard inactive inventories with no picks instead of refiltering large scans on the main thread.
            reports = reports.filter { $0.key == page || picks[$0.key]?.isEmpty == false }
                .mapValues { $0.excluding(next) }
            for (page, report) in reports {
                let kept = (picks[page] ?? [:]).filter { !next.contains($0.key) }
                // Ignoring a keeper can invalidate an entire group.
                picks[page] = TrashPlan(report: report, selection: Set(kept.keys)) == nil ? [:] : kept
            }
        }
    }

    // Another running copy may have protected a path since this review began.
    private func rulesAreCurrent() -> Bool {
        let saved = IgnoreList(defaults: .standard)
        guard ignored != saved else { return true }
        scanner.ignored = saved
        detections.removeAll { saved.contains($0.id) }
        malwareReport = nil
        exploration = nil
        reports.removeAll()
        picks.removeAll()
        care = nil
        maintenance.invalidate()
        showingSummary = false
        cloudReport = nil
        error = "The Ignore List changed in another session. No changes were made. Review the updated list and try again."
        return false
    }

    func chooseFolder(_ page: Page) {
        guard !locked else { return }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.directoryURL = FileManager.default.homeDirectoryForCurrentUser
        panel.message = page == .cloud ? "Choose a folder in iCloud Drive, Google Drive, Dropbox or OneDrive." :
            page == .space ? "Choose a folder on this Mac or a connected local drive." : "Choose a folder in your home directory."
        panel.prompt = page == .duplicates ? "Find Duplicates" : "Analyze"
        if panel.runModal() == .OK, let folder = panel.url {
            switch page {
            case .duplicates: start(.duplicates(folder))
            case .similar: start(.similar(folder))
            case .files: start(.files(folder))
            case .cloud: scanCloud(folder)
            default: explore(folder)
            }
        }
    }

    func rescan(_ report: Report) {
        runScan(report.scope.page) { scanner, progress in
            try scanner.rescan(report, progress: progress)
        } receive: { updated in
            self.reports[updated.scope.page] = updated
            self.picks[updated.scope.page] = [:]
        }
    }

    func start(_ scope: Scope) {
        runScan(scope.page) { scanner, progress in
            try scanner.scan(scope, progress: progress)
        } receive: { report in
            self.reports[scope.page] = report
            self.picks[scope.page] = [:]
        }
    }

    typealias CareOperation = @Sendable (CoveCore.Scanner, @Sendable (String, Int) -> Void) async throws -> CareReport

    func careOperation(background: Bool) -> CareOperation {
        var settings = maintenance.options(background: background)
        settings.includeStore = !background && settings.includeUpdates && includeStore
        settings.includePublishers = !background && settings.includeUpdates && includePublishers
        settings.ignoredUpdates = maintenance.ignoredUpdates
        settings.includeTrash = !background && maintenance.trash
        let options = settings
        let source = options.includeUpdates && includeBrew ? brew : nil
        return { [applications, browsers, mail, integrity, startup, leftovers, catalog, malware, trashInventory, history] scanner, progress in
            try await scanner.careScan(options: options, applications: applications, browsers: browsers,
                mail: mail, integrity: integrity, startup: startup, leftovers: leftovers, catalog: catalog, brew: source,
                malware: malware, trash: trashInventory, history: history, isRunning: appIsRunning, isKnown: appIsKnown, progress: progress)
        }
    }

    func startSmartScan(replacingSelection: Bool = false) {
        guard !locked else { return }
        if maintenance.malware && maintenance.protection.refreshing {
            error = "A signature update is in progress. Wait for it to finish before including ClamAV in Smart Scan."
            return
        }
        if !replacingSelection && selectedTaskCount > 0 {
            confirmingRescan = true
            return
        }
        runScan(.overview, operation: careOperation(background: false)) { result in
            self.maintenance.completed(result, background: false)
            self.accept(result)
        }
    }

    func accept(_ result: CareReport) {
        care = result
        careCategory = .cleanup
        showingSuggestions = false
        if let check = result.updates, check.date > (updates?.date ?? .distantPast) {
            updates = check
            maintenance.checkedVersions(check)
        }
        if let report = result.malware { acceptMalware(report) }
        else if result.options.includeMalware { maintenance.protection.history.record(.quick, failed: true) }
        if let report = result.integrity, report.date > (integrityReport?.date ?? .distantPast) { integrityReport = report }
        showingSummary = true
    }

    func showResults(_ page: Page) {
        guard !moving, !reviewing else { return }
        scanNotice = nil
        if page == .overview { showingSummary = smart != nil }
        self.page = page
    }

    func review(_ report: Report, replacingSelection: Bool = false) {
        let destination = report.scope.page
        if reports[destination]?.date != report.date {
            if !replacingSelection, picks[destination]?.isEmpty == false {
                pendingReview = report
                return
            }
            reports[destination] = report
            picks[destination] = [:]
        }
        let fromSummary = page == .overview && showingSummary
        page = destination
        if fromSummary { reviewTool = CareTool.allCases.first { $0.page == destination } }
    }

    func scanCloud(_ folder: URL? = nil) {
        runScan(.cloud) { [cloud] scanner, progress in
            try cloud.scan(folder, ignoring: scanner.ignored, progress: progress)
        } receive: { self.cloudReport = $0 }
    }

    func scanMalware(_ scope: MalwareScope) {
        protectionNotice = nil
        runScan(.malware, failed: {
            self.maintenance.protection.history.record(.init(scope), failed: true)
        }) { [malware] scanner, progress in
            try malware.scan(scope, ignoring: scanner.ignored, progress: progress)
        } receive: { self.acceptMalware($0) }
    }

    func acceptMalware(_ report: MalwareReport) {
        guard report.date > (malwareReport?.date ?? .distantPast) else { return }
        malwareReport = report
        maintenance.protection.history.record(report)
        let seen = Set(report.findings.map(\.id))
        detections.removeAll { seen.contains($0.id) }
        detections.insert(contentsOf: report.findings, at: 0)
    }

    enum ProtectionAction: Sendable {
        case isolate(MalwareFinding), restore(Quarantine.Entry)

        var event: ProtectionHistory.Action {
            switch self {
            case .isolate: .quarantine
            case .restore: .restore
            }
        }
    }

    func protect(_ action: ProtectionAction) {
        guard !locked, rulesAreCurrent() else { return }
        protectionNotice = nil
        beginOperation("Updating quarantine")
        Task {
            let result = await Task.detached(priority: .userInitiated) { [quarantine, ignored] in
                switch action {
                case .isolate(let finding):
                    guard let file = finding.file else { throw CocoaError(.fileWriteNoPermission) }
                    _ = try quarantine.isolate(file, threat: finding.threat, ignoring: ignored)
                case .restore(let entry): try quarantine.restore(entry, ignoring: ignored)
                }
            }.result
            moving = false
            startedAt = nil
            diskBefore = nil
            if case .failure(let error) = result {
                maintenance.protection.history.record(action.event, failed: true)
                self.error = error.localizedDescription
                return
            }
            maintenance.protection.history.record(action.event)
            switch action {
            case .isolate(let finding):
                detections.removeAll { $0.id == finding.id }
                protectionNotice = "Moved to quarantine. You can restore this file below."
            case .restore:
                protectionNotice = "Restored to Downloads with owner-only access. Rescan before opening."
            }
            care = nil
            reports.removeAll()
            picks.removeAll()
            exploration = nil
            showingSummary = false
        }
    }

    func verifySignatures() {
        runScan(.integrity) { [applications, integrity] _, progress in
            try integrity.scan(applications, progress: progress)
        } receive: { self.integrityReport = $0 }
    }

    func checkUpdates() {
        let source = includeBrew ? brew : nil
        runScan(.updates) { [applications, catalog, includeStore, includePublishers, excluded = maintenance.ignoredUpdates] _, progress in
            try await UpdateCheck.run(apps: applications, catalog: catalog, brew: source, includeStore: includeStore,
                                       includePublishers: includePublishers, excluding: excluded, progress: progress)
        } receive: {
            self.updates = $0
            self.maintenance.checkedVersions($0)
        }
    }

    func runScan<T: Sendable>(_ destination: Page, failed: (() -> Void)? = nil,
        operation: @escaping @Sendable (CoveCore.Scanner, @Sendable (String, Int) -> Void) async throws -> T,
        receive: @escaping (T) -> Void) {
        guard !locked else { return }
        maintenance.interrupt()
        page = destination
        busy = destination
        startedAt = .now
        scanNotice = nil
        phase = "Preparing"
        count = 0
        let id = UUID()
        token = id
        let job = Task.detached(priority: .userInitiated) { [self, scanner] in
            try await operation(scanner) { phase, count in
                Task { @MainActor in
                    if self.token == id { self.phase = phase; self.count = count }
                }
            }
        }
        scanTask = Task {
            let result = await withTaskCancellationHandler {
                await job.result
            } onCancel: { job.cancel() }
            guard token == id else { return }
            do {
                receive(try result.get())
                if page != destination { scanNotice = ScanNotice(page: destination, cancelled: false) }
            }
            catch { if !(error is CancellationError) { failed?(); self.error = error.localizedDescription } }
            scanTask = nil
            busy = nil
            startedAt = nil
            token = nil
        }
    }

    func cancel() {
        guard let busy = self.busy else { return }
        scanTask?.cancel()
        scanTask = nil
        self.busy = nil
        startedAt = nil
        token = nil
        scanNotice = ScanNotice(page: busy, cancelled: true)
    }

    private func beginOperation(_ message: String, total: Int? = nil) {
        maintenance.invalidate()
        removals.pause()
        moving = true
        startedAt = .now
        scanNotice = nil
        diskBefore = Disk()
        moveTotal = total
        count = total == nil ? -1 : 0
        phase = message
    }

    func confirm(_ plan: TrashPlan) {
        guard self.plan?.id == plan.id, !moving, !scanning else { return }
        self.plan = nil
        guard rulesAreCurrent() else { return }
        let total = plan.files.count
        beginOperation("Moving \(total.formatted()) \(total == 1 ? "file" : "files") to Trash", total: total)
        Task {
            let results = await Task.detached(priority: .userInitiated) { [self, ignored] in
                plan.moveToTrash(ignoring: ignored) { number in
                    Task { @MainActor in if moveTotal != nil { count = max(count, number) } }
                }.map(ActivityRecord.file)
            }.value
            await finish(results)
        }
    }

    func confirm(_ request: ToolRequest) {
        guard toolRequest?.id == request.id, !moving, !scanning else { return }
        toolRequest = nil
        guard rulesAreCurrent() else { return }
        if request.conflicts(with: ignored) {
            error = "Your selection overlaps the Ignore List. No changes were made. Scan again."
            return
        }
        let total: Int?
        switch request.action {
        case .smart(let plan):
            guard care != nil, plan.updates?.items.allSatisfy(eligibleUpgrades.contains) != false,
                  plan.helpers.allSatisfy(eligibleHelpers.contains),
                  Set(plan.updates?.items.map(\.id) ?? []) == selectedUpgrades,
                  Set(plan.helpers.map(\.id)) == selectedHelpers,
                  plan.cleanup?.sections.allSatisfy({ group in
                      group.items.allSatisfy { picks[.overview]?[$0.url] == $0.bytes }
                  }) != false,
                  plan.refresh == refreshDefinitions, !plan.refresh || canRefreshSignatures,
                  plan.count == selectedTaskCount else {
                error = "The available tasks changed. Review your selection again."
                return
            }
            total = plan.count
            runningTasks = true
        case .upgrade(let queue):
            let eligible = visibleUpdates?.rows.compactMap(\.upgrade) ?? []
            guard includeBrew, queue.items.allSatisfy(eligible.contains) else {
                error = "The update selection changed. Check for updates again."
                return
            }
            updatingApps = true
            total = queue.items.count
        default: total = nil
        }
        if total != nil { operationStop = OSAllocatedUnfairLock(initialState: false) }
        beginOperation(request.progress, total: total)
        Task {
            let results = await Task.detached(priority: .userInitiated) {
                [self, stop = operationStop, applications, leftovers, xcode, docker, brew, cloud, startup, browsers, models, mail, privacy, advanced, ignored, malware] () -> [ActivityRecord] in
                let progress: @Sendable (Int, String) -> Void = { [self] number, stage in
                    Task { @MainActor in
                        guard operationStop != nil, number >= count, stop?.withLock({ !$0 }) == true else { return }
                        phase = updatingApps ? "Checking and updating \(stage)" : stage
                        count = number
                    }
                }
                switch request.action {
                case .smart(let plan):
                    return plan.execute(ignoring: ignored, browsers: browsers, xcode: xcode, mail: mail,
                                      startup: startup, malware: malware, brew: brew,
                                      isRunning: appIsRunning, xcodeIsBusy: xcodeIsBusy,
                                      shouldStop: { stop?.withLock { $0 } ?? true }, progress: progress)
                case .advanced(let items):
                    return advanced.clean(items, ignoring: ignored).map(ActivityRecord.tool)
                case .mail(let items):
                    return mail.clean(items, isRunning: appIsRunning).map(ActivityRecord.tool)
                case .restore(let receipts):
                    return TrashRecovery.restore(receipts, ignoring: ignored)
                case .manageApps(let plan):
                    return applications.execute(plan, isRunning: appIsRunning).map(ActivityRecord.tool)
                case .ai(let items):
                    return models.clean(items, isRunning: appIsRunning).map(ActivityRecord.tool)
                case .privacy(let declaration):
                    do {
                        try privacy.reset(declaration)
                        return [.privacy(declaration, error: nil)]
                    } catch { return [.privacy(declaration, error: error.localizedDescription)] }
                case .browser(let items):
                    return browsers.clean(items, isRunning: appIsRunning).map(ActivityRecord.tool)
                case .cloud(let files):
                    return cloud.release(files).map(ActivityRecord.cloud)
                case .startup(let item, let enabled):
                    do {
                        try startup.setEnabled(enabled, for: item)
                        return [.startup(item, enabled: enabled, error: nil)]
                    } catch { return [.startup(item, enabled: enabled, error: error.localizedDescription)] }
                case .upgrade(let queue):
                    return brew.install(queue, isRunning: appIsRunning,
                                        shouldStop: { stop?.withLock { $0 } ?? true }, progress: progress)
                case .leftovers(let items):
                    return leftovers.clean(items, isKnown: appIsKnown).map(ActivityRecord.tool)
                case .uninstall(let app, let extras):
                    return applications.uninstall(app, extras: extras, isRunning: appIsRunning).map(ActivityRecord.tool)
                case .xcode(let items):
                    return xcode.clean(items, isBusy: xcodeIsBusy).map(ActivityRecord.tool)
                case .docker(let report):
                    do { return [.docker(reclaimed: try docker.prune(report), error: nil)] }
                    catch { return [.docker(reclaimed: nil, error: error.localizedDescription)] }
                }
            }.value
            operationStop = nil
            updatingApps = false
            if let refresh = results.first(where: { $0.kind == .definitions }) {
                maintenance.protection.didRefresh(workspace: self, issue: refresh.failure)
            }
            if case .manageApps(let plan) = request.action, let removal = plan.apps.first?.removed,
               !results.isEmpty, results.allSatisfy({ !$0.failed }) {
                removals.dismiss(removal)
            }
            var outstanding = [String]()
            if case .smart(let plan) = request.action, let care { outstanding = followUp(for: care, plan: plan) }
            await finish(results, skipped: total.map { $0 - results.count } ?? 0, outstanding: outstanding)
        }
    }

    func deletePermanently(_ selection: TrashDeletion) {
        guard !locked, rulesAreCurrent() else { return }
        guard !selection.conflicts(with: ignored) else {
            error = "A selected item is protected. Rescan Trash before continuing."
            return
        }
        let stop = OSAllocatedUnfairLock(initialState: false)
        operationStop = stop
        permanentlyDeleting = true
        beginOperation("Rechecking selected Trash files", total: selection.count)
        Task {
            let results = await Task.detached(priority: .userInitiated) { [self, ignored] in
                selection.execute(ignoring: ignored, shouldStop: { stop.withLock { $0 } }) { number, message in
                    Task { @MainActor in
                        guard permanentlyDeleting, !stop.withLock({ $0 }), number >= count else { return }
                        phase = message
                        count = number
                    }
                }
            }.value
            operationStop = nil
            await finish(results, skipped: selection.count - results.count)
        }
    }

    func stopOperation() {
        guard let operationStop else { return }
        operationStop.withLock { $0 = true }
        self.operationStop = nil
        phase = "Stopping after the current item"
    }

    private func finish(_ results: [ActivityRecord], skipped: Int = 0, outstanding: [String] = []) async {
        phase = "Saving activity"
        moveTotal = nil
        count = -1
        await loadHistory()
        history = await history?.adding(results)
        let before = diskBefore?.reading
        let after = Disk()?.reading
        lastRun = runningTasks ? CareOutcome(results, planned: results.count + skipped, before: before,
                                            after: after, outstanding: outstanding) : nil
        lastOutcome = runningTasks ? nil : CleanupOutcome(results, skipped: skipped, before: before, after: after,
                                                         emptyKind: permanentlyDeleting ? .permanent : .trash)
        runningTasks = false
        permanentlyDeleting = false
        trashRevision += 1
        diskBefore = nil
        care = nil
        maintenance.invalidate()
        updates = nil
        cloudReport = nil
        integrityReport = nil
        showingSummary = false
        reports.removeAll()
        exploration = nil
        picks.removeAll()
        moving = false
        startedAt = nil
        page = .activity
        guard lastOutcome == nil, lastRun == nil else { return }
        let failures = results.filter { $0.failure != nil }
        if let first = failures.first?.failure {
            error = results.count == 1 ? first : "\(failures.count) of \(results.count) items couldn’t be processed. See Activity for details."
        }
    }

    func openTrash() {
        if !NSWorkspace.shared.open(FileManager.default.homeDirectoryForCurrentUser.appending(path: ".Trash")) {
            error = "Open Trash from the Dock to see or restore files."
        }
    }
}

struct Disk {
    let total: Int64
    let available: Int64
    var reading: StorageTrend.Point? { StorageTrend.Point(available: available, total: total) }

    init?() {
        guard let values = try? FileManager.default.homeDirectoryForCurrentUser.resourceValues(
            forKeys: [.volumeTotalCapacityKey, .volumeAvailableCapacityKey]),
              let total = values.volumeTotalCapacity, total > 0, let free = values.volumeAvailableCapacity else { return nil }
        self.total = Int64(total)
        available = Int64(max(0, min(free, total)))
    }
}

@MainActor @Observable
final class Metrics {
    private var source = MacVitals()
    let health = HealthMonitor()
    let trends = StorageTrends()
    var disk = Disk()
    var updated = Date()
    var samples: [MacSample] = []
    var latest: MacSample? { samples.last }

    func refresh() {
        disk = Disk()
        trends.observe(available: disk?.available, total: disk?.total)
        updated = Date()
    }

    @ObservationIgnored private var sampler: Task<Void, Never>?

    func start() {
        guard sampler == nil else { return }
        refresh()
        sampler = Task { await run() }
    }

    private func run() async {
        while !Task.isCancelled {
            samples.append(source.sample())
            if samples.count > 300 { samples.removeFirst() }
            if Date().timeIntervalSince(updated) >= 20 { refresh() }
            health.growth = trends.alert
            if let latest { health.check(latest, freeBytes: disk?.available) }
            try? await Task.sleep(for: .seconds(2))
        }
    }
}
