import SwiftUI
import CoveCore
import os

@MainActor @Observable
final class Workspace {
    var page = Page.overview {
        didSet {
            if oldValue == .developer && page != .developer {
                showingDocker = false
                showingEnvironments = false
            }
            if page != .startup { startupOwner = nil }
            if oldValue == .files && page != .files { reviewingCaptures = false }
            if oldValue == .downloads && page != .downloads { showingInstallers = false }
            if oldValue == .ai && page != .ai { showingAssistants = false }
            if oldValue != page { reviewTool = nil }
            if page != .cloud, cloudReport?.goalStart != nil { cloudReport = nil }
            if page != .trash { trashDrive = nil; trashCleanupID = nil }
            if page != .activity { showingRecovery = false }
        }
    }
    var reviewingCaptures = false
    var showingInstallers = false
    var startupOwner: URL?
    var showingRecovery = false
    var showingBrowserCare = false
    var showingDocker = false
    var showingEnvironments = false
    var showingAssistants = false
    var changedExplorerFiles: ExplorerSelection.Review?
    var explorerSelection = ExplorerSelection() {
        didSet { changedExplorerFiles = nil }
    }
    var exploration: SpaceInventory? {
        didSet { if exploration == nil { explorerSelection = ExplorerSelection() } }
    }
    let removals = AppRemovalWatch()
    var monitorTab = MonitorTab.system
    var reports: [Page: Report] = [:]
    var picks: [Page: [URL: Int64]] = [:]
    let maintenance = Maintenance()
    let beaconUpdates = BeaconUpdates()
    var reviewTool: CareTool?
    var careFiles: CareFileSession?
    var smart: SmartReport? { care?.smart }
    var care: CareReport? {
        didSet {
            clearTaskSelection()
            maintenance.goalDownloads = nil
        }
    }
    var trashDrive: ConnectedDrive?
    private(set) var trashCleanupID: UUID?
    var cleanupSession: CleanupSession?
    var queueFilter = CleanupRetry.QueueFilter()

    func reviewCleanup(_ id: UUID) {
        guard !locked, let history, !history.outstandingMoves(in: id).isEmpty else { return }
        trashDrive = nil
        trashCleanupID = id
        page = .trash
    }
    let trashInventory = TrashInventory()
    private(set) var trashRevision = 0
    var rememberSources = UserDefaults.standard.stringArray(forKey: "manualUpdateSources") != nil {
        didSet { saveSources(resetReport: false) }
    }
    var includeStore = UserDefaults.standard.stringArray(forKey: "manualUpdateSources")?.contains("store") == true {
        didSet { saveSources() }
    }
    var publisherApprovalPending = AppRelease.needsPublisherReview(UserDefaults.standard.stringArray(forKey: "manualUpdateSources"))
    var includePublishers = UserDefaults.standard.stringArray(forKey: "manualUpdateSources")?.contains(AppRelease.publisherScope) == true {
        didSet {
            if includePublishers { publisherApprovalPending = false }
            saveSources()
        }
    }
    var includeBrew = UserDefaults.standard.stringArray(forKey: "manualUpdateSources")?.contains("brew") == true {
        didSet { saveSources() }
    }
    var verifyingUpdates = Set<URL>()
    var verificationNote: String?
    @ObservationIgnored var verificationTask: Task<Void, Never>?
    var systemUpdates: SystemUpdateReport?
    var updates: UpdateCheck? {
        didSet {
            if oldValue?.date != updates?.date {
                selectedUpgrades.removeAll()
                endVerification()
                verificationNote = nil
            }
        }
    }
    var pendingUpdates = PendingUpdates(saved: UserDefaults.standard.data(forKey: "pendingAppUpdates")) {
        didSet { UserDefaults.standard.set(pendingUpdates.saved, forKey: "pendingAppUpdates") }
    }
    var updateRun: UpdateRun?
    var selectedUpgrades = Set<String>()
    var selectedHelpers = Set<URL>()
    var refreshDefinitions = false
    var lastRun: CareOutcome?
    var visibleUpdates: UpdateCheck? { updates.map(maintenance.visible) }

    func checks(for report: CareReport) -> [CareCheck] {
        guard let versions = report.updates else { return report.checks }
        let current = CareCheck.updates(displayedVersions(versions), enabled: true)
        return report.checks.map { $0.id == .updates ? current : $0 }
    }
    var libraryScan: LibraryScan?
    var libraryPicks = Set<String>()
    var photoReview: PhotoPage?
    var reviewingPhotos: Bool {
        get { photoReview != nil }
        set { if !newValue { photoReview = nil } }
    }
    var cloudInventory: CloudInventory? {
        didSet {
            if cloudInventory == nil || oldValue?.started != cloudInventory?.started { inventoryMarks.removeAll() }
        }
    }
    var inventoryMarks = [URL: CloudFile]()

    func reviewInventoryDownloads() {
        guard !locked, rulesAreCurrent(), cloudInventory != nil, !inventoryMarks.isEmpty else { return }
        let files = inventoryMarks.values.sorted { $0.url.path < $1.url.path }
        let goal = maintenance.cleanupGoal
        runScan(.cloud) { [cloud, home = maintenance.home, cleanup = care?.cleanup, picks, explorerSelection] scanner, _ in
            let selected = Set(picks.values.flatMap { $0.keys } + explorerSelection.selected.map(\.url))
            return try cloud.reviewDownloads(files, home: home, goal: goal, cleanup: cleanup, selected: selected, ignoring: scanner.ignored)
        } receive: { fresh in
            self.maintenance.refreshGoal()
            guard self.page == .cloud, self.rulesAreCurrent(), self.maintenance.cleanupGoal?.start.date == fresh.goalStart,
                  goal == nil || (self.maintenance.remainingGoal ?? 0) > 0 else {
                self.error = "Check the current goal, free space and exclusions before reviewing downloads again."
                return
            }
            self.cloudReport = fresh
            self.cloudMessage = "Rechecked selection only. Scan again for all files."
            self.toolRequest = ToolRequest(action: .cloud(fresh.files))
        }
    }

    func indexCloud(_ action: CloudInventory.Action, page: Int = 0, copies: Bool = false, query: CloudInventory.Query? = nil) {
        guard !locked, rulesAreCurrent() else { return }
        let filters = query ?? cloudInventory?.query ?? .init()
        runScan(.cloud) { [cloud, home = maintenance.home] scanner, progress in
            try cloud.inventory(home: home, ignoring: scanner.ignored, action: action,
                                page: page, copiesOnly: copies, query: filters, progress: progress)
        } receive: {
            guard self.rulesAreCurrent() else { self.cloudInventory = nil; return }
            if action == .refresh { self.inventoryMarks.removeAll() }
            self.cloudInventory = $0
            self.maintenance.refreshGoal()
        }
    }

    var cloudReport: CloudReport? { didSet { restoredCloud = nil; cloudInventory = nil } }
    var restoredCloud: CloudDraft?
    var cloudDraft: CloudDraft?
    private(set) var savingCloudDraft = false
    var cloudMessage: String?
    var cloudPausable: Bool { busy == .cloud && deepControl != nil }

    func toggleCloudPause() {
        guard cloudPausable, !stoppingSmartScan, !deepPaused || deepWaiting else { return }
        deepPaused.toggle()
        deepWaiting = false
        deepControl?.setPaused(deepPaused)
    }

    func loadCloudDraft() async {
        let home = maintenance.home
        do { cloudDraft = try await Task.detached { try CloudDraft.load(home: home) }.value }
        catch { cloudMessage = "Couldn’t read the local cloud review draft." }
    }

    func saveCloudDraft(_ draft: CloudDraft?) {
        guard !locked else { return }
        let home = maintenance.home
        guard !savingCloudDraft else { return }
        savingCloudDraft = true
        Task {
            defer { savingCloudDraft = false }
            do {
                try await Task.detached {
                    if let draft { try draft.save(home: home) }
                    else { try CloudDraft.forget(home: home) }
                }.value
                cloudDraft = draft
                cloudMessage = draft == nil ? "Draft forgotten." : "Private draft saved for seven days."
            } catch { cloudMessage = "Draft could not be changed." }
        }
    }
    var integrityReport: IntegrityReport?
    var malware = MalwareScanner()
    let quarantine = Quarantine()
    private(set) var malwareReport: MalwareReport?
    private(set) var detections: [MalwareFinding] = []
    var protectionNotice: String?
    var privacySearch = ""
    var careCategory = CareCategory.cleanup
    var settingGoal = false
    var planningDrop: StorageTimeline.BackgroundDrop?
    var showingSuggestions = false {
        didSet { if showingSuggestions { showingCoverage = false } }
    }
    var showingCoverage = false
    var coverageNotice: String?
    private var retrying: CareTool?
    private var scheduledReport = false
    private var localDraftReport = false
    var confirmingRescan = false
    private(set) var requestedQuickScan = false
    private(set) var continuingDeepScan = false
    private(set) var stoppingSmartScan = false
    var showingSummary = false
    var showingGuide = !UserDefaults.standard.bool(forKey: "hasSeenGuide")
    var lastOutcome: CleanupOutcome?
    private var diskBefore: Disk?
    var pendingReview: Report?
    var plan: TrashPlan?
    var toolRequest: ToolRequest?
    var remainingCapacity: Int {
        max(0, BulkCleanup.capacity - (history?.remaining.reduce(0) { $0 + $1.remaining } ?? 0))
    }
    var cleanupRetries: [CleanupRetry] { history?.cleanupRetries ?? [] }
    private(set) var blockingApps = [UUID: String]()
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
        Task { _ = try? await scanner.explorerDraft() }
        Task { _ = try? await scanner.photoDraft() }
    }

    private func loadHistory() async {
        guard history == nil else { return }
        let task = loadingHistory ?? Task.detached { await ActivityHistory.load(ignoring: IgnoreList(defaults: .standard)) }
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
                queueFilter = .init()
                showingRecovery = false
                lastOutcome = nil
                lastRun = nil
                cleanupSession = nil
                blockingApps.removeAll()
                maintenance.invalidateTrashReminder()
                trashRevision += 1
            }
            catch { self.error = "Couldn’t clear history. Check access to Application Support or reopen TidyBeacon if the history changed." }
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
    private var fileChecks: FileUseChecks?
    var activeProbe: FileUseChecks.Probe? { fileChecks?.activeProbe }
    private(set) var updatingApps = false
    private(set) var runningTasks = false
    private(set) var permanentlyDeleting = false
    var error: String?
    var phase = ""
    var count = 0
    var busy: Page?
    var moving = false
    private(set) var previewChecks = [CareCheck]()
    private(set) var deepChecks = Set<CareTool>()
    private var deepControl: CarePacing?
    private var resumeDelivery: (() -> Void)?
    private(set) var deepPaused = false
    private(set) var deepWaiting = false
    enum ScanControl: String {
        case idle, scanning, pausing = "Pausing…", paused = "Resume Deep Scan"
        case resuming = "Resuming…", checking = "Validating…", stopping = "Stopping…"
    }
    var scanControl: ScanControl {
        if stoppingSmartScan { return .stopping }
        guard busy == .overview else { return .idle }
        if recheckingPreview { return deepPaused ? .resuming : .checking }
        if deepPaused { return deepWaiting ? .paused : .pausing }
        return .scanning
    }
    #if DEBUG
    @ObservationIgnored var closePressed: ContinuousClock.Instant?
    @ObservationIgnored var stopPressed: ContinuousClock.Instant?
    @ObservationIgnored var pausePressed: ContinuousClock.Instant?
    @ObservationIgnored private(set) var controlEvents = [(ScanControl, ContinuousClock.Instant)]()
    #endif
    private func noteControl() {
        #if DEBUG
        if controlEvents.count >= 32 { controlEvents.removeFirst() }
        controlEvents.append((scanControl, .now))
        #endif
    }
    private(set) var deepLimited = false
    private var droppedOnResume = 0
    var resumeNotice: String? {
        guard droppedOnResume > 0 else { return nil }
        return "Cleared \(droppedOnResume) changed or ineligible \(droppedOnResume == 1 ? "choice" : "choices") on resume."
    }
    private var resuming: Task<[URL: Int64], Error>?
    // Pages are immutable. Updating one category must not rebuild other open lists.
    @MainActor @Observable final class PreviewGroup {
        let id: SmartCleanup.Category
        @ObservationIgnored private(set) var pages = [SmartCleanup.Section]()
        private(set) var count = 0
        private(set) var bytes: Int64 = 0
        var expanded = false
        @ObservationIgnored var onScreen = true
        private(set) var shown = 1
        private(set) var visibleCount = 0

        func showNext(after page: Int) {
            guard expanded, page == shown, shown < pages.count else { return }
            visibleCount += pages[shown].items.count
            shown += 1
        }

        init(_ id: SmartCleanup.Category) { self.id = id }

        func append(_ page: SmartCleanup.Section) {
            pages.append(page)
            if pages.count == 1 { visibleCount = page.items.count }
            count += page.items.count
            bytes += page.bytes
        }
    }
    private(set) var previewGroups = [PreviewGroup]()
    var previewSections: [SmartCleanup.Section] { previewGroups.flatMap(\.pages) }
    // Observe one item per checkbox. A bulk recheck replaces the selection atomically.
    @MainActor @Observable
    final class PreviewSelection {
        @ObservationIgnored private(set) var picks: [URL: Int64]
        private(set) var count: Int
        private(set) var bytes: Int64

        init(_ picks: [URL: Int64] = [:]) {
            self.picks = picks
            count = picks.count
            bytes = picks.values.reduce(0, +)
        }

        subscript(_ url: URL) -> Int64? {
            access(keyPath: \.[url])
            return picks[url]
        }

        // Invalidate only the changed checkboxes and publish one aggregate per gesture.
        func set(_ items: [SmartCleanup.Entry], selected: Bool) {
            var total = bytes
            for item in items {
                let url = item.url
                let old = picks[url]
                guard selected != (old != nil) else { continue }
                withMutation(keyPath: \.[url]) { picks[url] = selected ? item.bytes : nil }
                total += selected ? item.bytes : -(old ?? 0)
            }
            if count != picks.count { count = picks.count }
            if bytes != total { bytes = total }
        }
    }
    private(set) var previewSelection = PreviewSelection()
    var previewPicks: [URL: Int64] { previewSelection.picks }
    private var previewPosition = CareDraft.Position()
    @ObservationIgnored private var stoppingReview: CareFileSession?
    private var stoppedPreview: CareDraft.Stopped?
    var stoppedPreviewCount: Int { stoppedPreview?.count ?? 0 }
    @ObservationIgnored private var preparingPreview: Task<CareDraft.Stopped, Never>?
    #if DEBUG
    @ObservationIgnored var progressProbe: (@Sendable (String, Int) -> Void)?
    @ObservationIgnored var scanWorkerExited: (@Sendable () -> Void)?
    #endif
    private(set) var recheckingPreview = false
    var previewNotice: String?
    private(set) var previewSpace: SpaceProgress?
    private var scanTask: Task<Void, Never>?
    private var token: UUID?
    var scanning: Bool { busy != nil }
    var reviewing: Bool { careFiles != nil || plan != nil || changedExplorerFiles != nil || toolRequest != nil || reviewingPhotos || showingGuide || pendingReview != nil }
    var locked: Bool { savingCloudDraft || moving || scanning || reviewing || beaconUpdates.showing || beaconUpdates.installing }

    func updateIgnoreList(_ urls: [URL], remove: Bool = false) {
        guard !locked, rulesAreCurrent() else { return }
        var next = ignored
        for url in urls {
            if remove { next.remove(url) } else { next.insert(url) }
        }
        guard next != ignored else { return }
        next.save(to: .standard)
        scanNotice = nil
        maintenance.invalidateTrashReminder()
        scanner.ignored = next
        updates = nil
        integrityReport = nil
        maintenance.reconnectWatches(workspace: self)
        detections.removeAll { next.contains($0.id) }
        malwareReport = nil
        exploration = nil
        care = nil
        maintenance.invalidate()
        showingSummary = false
        cloudReport = nil
        for target in [Page.duplicates, .similar] where reports[target]?.duplicateIndex != nil {
            reports[target] = nil
            picks[target] = nil
            duplicateMarks[target] = nil
            duplicateNotice[target] = nil
        }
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
    func rulesAreCurrent() -> Bool {
        let saved = IgnoreList(defaults: .standard)
        guard ignored != saved else { return true }
        maintenance.invalidateTrashReminder()
        scanner.ignored = saved
        updates = nil
        integrityReport = nil
        maintenance.reconnectWatches(workspace: self)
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

    private var duplicateMarks = [Page: DuplicateDraft]()
    var duplicateNotice = [Page: String]()

    func indexedSelection(_ report: Report) -> DuplicateDraft? {
        let target = report.scope.page
        do {
            return try DuplicateDraft(report: report, selected: Set(picks[target, default: [:]].keys), prior: duplicateMarks[target])
        } catch {
            self.error = "Review up to \(DuplicateDraft.limit) files at once. Clear changed selections and keep one original."
            return nil
        }
    }

    func reviewIndexed(_ report: Report) {
        let target = report.scope.page
        guard !locked, rulesAreCurrent(), let draft = indexedSelection(report) else { return }
        runScan(target) { scanner, _ in
            try draft.review(report, scanner: scanner)
        } receive: { plan in
            guard self.rulesAreCurrent(), self.page == target, self.reports[target]?.date == report.date,
                  self.picks[target] == draft.picks else { return }
            self.plan = plan
        }
    }

    func duplicatePass(_ folder: URL?, _ action: DuplicateIndex.Action, query: DuplicateIndex.Query? = nil) {
        guard !locked, rulesAreCurrent() else { return }
        let target: Page = page == .similar ? .similar : .duplicates
        let old = reports[target]
        var marks: DuplicateDraft?
        switch action {
        case .page, .save, .discard:
            guard let old, let draft = indexedSelection(old) else { return }
            marks = draft
        default:
            guard picks[target, default: [:]].isEmpty else {
                error = "Review or clear selected files first."
                return
            }
        }
        let filters = query ?? (marks == nil ? nil : old?.duplicateIndex?.query) ?? .init()
        runScan(target) { scanner, progress in
            try scanner.scanDuplicates(folder, action: action, query: filters, similar: target == .similar, progress: progress)
        } receive: { report in
            guard self.rulesAreCurrent() else { return }
            self.duplicateNotice[target] = nil
            let index = report?.duplicateIndex
            self.duplicateMarks[target] = index?.restored ?? (marks?.picks.isEmpty == false && old?.duplicateIndex?.started == index?.started ? marks : nil)
            self.reports[target] = report
            self.picks[target] = self.duplicateMarks[target]?.picks ?? [:]
            if let restored = index?.restored {
                self.duplicateNotice[target] = "Restored \(restored.count) marks. Dropped \((index?.savedCount ?? 0)-restored.count) after fresh checks."
            }
            if case .save = action, report != nil { self.duplicateNotice[target] = "Saved on this Mac until the index expires." }
            if report == nil && folder != nil { self.error = "The saved scan expired or exclusions changed. Start a new scan." }
        }
    }

    func chooseFolder(_ page: Page, captures: Bool = false, investigating event: StorageTimeline.Event? = nil,
                      checkpoint: DuplicateIndex.Action? = nil) {
        guard !locked else { return }
        if captures && picks[.files]?.isEmpty == false {
            self.page = .files
            error = "Review or clear your Large & Old selection before choosing a screen capture folder."
            return
        }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.directoryURL = FileManager.default.homeDirectoryForCurrentUser
        panel.message = page == .cloud ? "Choose a folder in iCloud Drive, Google Drive, Dropbox or OneDrive." :
            page == .space ? "Choose a folder on this Mac or a connected local drive." : "Choose a folder in your home directory."
        if checkpoint != nil {
            panel.message = "Choose the same local folder to resume. Saves paths, file identities and fingerprints on this Mac for seven days. Marks are saved only on request. Approvals are never saved."
            if page == .similar { panel.message = (panel.message ?? "") + " Includes small 16×16 color samples of your images." }
        }
        panel.prompt = page == .duplicates ? "Find Duplicates" : "Analyze"
        if event != nil {
            panel.message = "Choose a local folder in your home to compare with a saved baseline and look for changes during the drop. This scan is read-only."
            panel.prompt = "Investigate"
        }
        if captures {
            panel.message = "Choose a local folder such as Desktop to review screenshots and screen recordings."
            panel.prompt = "Find Screen Captures"
        }
        if panel.runModal() == .OK, let folder = panel.url {
            switch page {
            case .duplicates:
                if let checkpoint { duplicatePass(folder, checkpoint) }
                else { start(.duplicates(folder)) }
            case .similar:
                if let checkpoint { duplicatePass(folder, checkpoint) }
                else { start(.similar(folder)) }
            case .files: start(.files(folder), captures: captures || reviewingCaptures)
            case .cloud: scanCloud(folder)
            default: explore(folder, investigating: event)
            }
        }
    }

    func retryComparisons(_ report: Report) {
        guard !locked, rulesAreCurrent() else { return }
        let selected = picks[.duplicates] ?? [:]
        runScan(.duplicates) { scanner, progress in
            let updated = try scanner.retryComparisons(report, progress: progress)
            return (updated, updated.retainedDuplicatePicks(selected, from: report))
        } receive: { updated, retained in
            guard self.rulesAreCurrent(), self.reports[.duplicates]?.date == report.date else { return }
            self.reports[.duplicates] = updated
            self.picks[.duplicates] = retained
        }
    }

    func rescan(_ report: Report) {
        if report.duplicateIndex != nil, let folder = report.roots.first, page == report.scope.page {
            duplicatePass(folder, .refresh)
            return
        }
        runScan(report.scope.page) { scanner, progress in
            try scanner.rescan(report, progress: progress)
        } receive: { updated in
            self.reports[updated.scope.page] = updated
            self.picks[updated.scope.page] = [:]
        }
    }

    func start(_ scope: Scope, captures: Bool = false) {
        if scope.page == .duplicates || scope.page == .similar {
            let target = scope.page
            guard picks[target, default: [:]].isEmpty else { error = "Review or clear marks first."; return }
            duplicateMarks[target] = nil
            duplicateNotice[target] = nil
        }
        runScan(scope.page) { scanner, progress in
            try scanner.scan(scope, progress: progress)
        } receive: { report in
            if scope.page == .files { self.reviewingCaptures = captures }
            self.reports[scope.page] = report
            self.picks[scope.page] = [:]
        }
    }

    @ObservationIgnored weak var scanHealth: HealthMonitor?

    var reviewInterval: Int { deepControl?.reviewInterval() ?? 150 }

    func interactingWithPreview() { deepControl?.interacting() }

    func setPreview(_ entry: SmartCleanup.Entry, selected: Bool) {
        setPreview([entry], selected: selected)
    }

    func setPreviewPage(_ index: Int, in group: PreviewGroup, selection: PreviewSelection, selected: Bool) {
        guard selection === previewSelection, group.expanded,
              previewGroups.contains(where: { $0 === group }), (0..<group.shown).contains(index) else { return }
        setPreview(group.pages[index].items, selected: selected)
    }

    private func setPreview(_ items: [SmartCleanup.Entry], selected: Bool) {
        guard busy == .overview, !deepChecks.isEmpty, !stoppingSmartScan, !recheckingPreview else { return }
        interactingWithPreview()
        previewSelection.set(items, selected: selected)
    }

    func openCareFiles(early: Bool = false) {
        guard rulesAreCurrent(), careFiles == nil else { return }
        if early {
            guard busy == .overview, !deepChecks.isEmpty, !previewGroups.isEmpty,
                  !stoppingSmartScan, !recheckingPreview else { return }
            interactingWithPreview()
            careFiles = CareFileSession(sections: previewSections, options: scanOptions(background: false),
                                        picks: previewPicks, date: nil, position: previewPosition)
        } else if !locked, let care {
            careFiles = CareFileSession(sections: care.cleanup.sections, options: care.options,
                                        picks: picks[.overview] ?? [:], date: care.date)
        }
    }

    private func dismissReview() {
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) { careFiles = nil }
    }

    func closeCareFiles(_ review: CareFileSession, discarding: Bool = false) {
        guard careFiles === review, !review.closing, !stoppingSmartScan else { return }
        if !discarding {
            guard review.ready, rulesAreCurrent(), review.date == nil, busy == .overview,
                  !deepChecks.isEmpty, !recheckingPreview else { return }
            review.flush(in: self)
            previewSelection = review.selection
            previewPosition = review.currentPosition
        }
        review.close()
        Task {
            await review.waitForWorker()
            if careFiles === review { dismissReview() }
        }
    }

    func applyCareFiles(_ review: CareFileSession) {
        guard careFiles === review, review.ready, rulesAreCurrent(), let date = review.date,
              !scanning, care?.date == date else { return }
        review.flush(in: self)
        picks[.overview] = review.selection.picks
        careFiles = nil
    }

    func clearPreview() {
        guard !stoppingSmartScan, !recheckingPreview else { return }
        interactingWithPreview()
        previewSelection = PreviewSelection()
        previewPosition = .init()
    }

    func toggleDeepPause() {
        guard busy == .overview, let control = deepControl, !stoppingSmartScan, !recheckingPreview else { return }
        if !deepPaused {
            deepPaused = true
            noteControl()
            control.setPaused(true)
            return
        }
        guard deepWaiting else { return }
        guard rulesAreCurrent(), deepChecks == scanOptions(background: false).enabledChecks else {
            error = "Scan settings changed. Start a new Smart Scan."
            cancel()
            return
        }
        recheckingPreview = true
        noteControl()
        let choices = previewPicks
        let job = Task.detached(priority: .userInitiated) { [previewSections, ignored, browsers, home = maintenance.home] in
            try CareReport.recheckPreview(choices, sections: previewSections, home: home, ignored: ignored,
                                          browsers: browsers, isRunning: appIsRunning)
        }
        resuming = job
        Task {
            let result = await job.result
            guard control === deepControl, !stoppingSmartScan else { return }
            resuming = nil
            guard case .success(let valid) = result else { cancel(); return }
            previewSelection = PreviewSelection(valid)
            droppedOnResume += choices.count - valid.count
            recheckingPreview = false
            deepPaused = false
            deepWaiting = false
            noteControl()
            control.setPaused(false)
            let delivery = resumeDelivery
            resumeDelivery = nil
            delivery?()
        }
    }

    private func freezePreview() async throws -> ([URL: Int64], [SmartCleanup.Section]) {
        // Pause can arrive between the final worker checkpoint and this main-actor hop.
        while deepPaused {
            if !deepWaiting { deepWaiting = true; noteControl() }
            try await Task.sleep(for: .milliseconds(40))
        }
        try Task.checkCancellation()
        recheckingPreview = true
        // Validate both sets together. Cancelling the sheet must leave only the original marks.
        var draft = previewPicks
        if let review = careFiles, review.date == nil {
            draft.merge(review.selection.picks) { original, _ in original }
        }
        if !draft.isEmpty {
            phase = "Rechecking early choices"
            count = 0
        }
        return (draft, previewSections)
    }

    typealias CareOperation = @Sendable (CoveCore.Scanner, @Sendable (String, Int) -> Void) async throws -> CareReport

    private func scanOptions(background: Bool, quick: Bool = false, localOnly: Bool = false) -> CareOptions {
        if quick {
            var options = CareOptions.quick
            options.excluded = maintenance.skippedChecks.intersection(options.enabledChecks)
            return options
        }
        var settings = maintenance.options(background: background)
        if localOnly { settings.includeUpdates = false }
        settings.includeStore = !background && settings.includeUpdates && includeStore
        settings.includePublishers = !background && settings.includeUpdates && includePublishers
        settings.ignoredUpdates = maintenance.ignoredUpdates
        settings.includeTrash = !background && maintenance.trash
        settings.includeAdvanced = !background && maintenance.deep
        return settings
    }

    func careOperation(background: Bool, quick: Bool = false, localOnly: Bool = false, retry: (report: CareReport, tool: CareTool)? = nil) -> CareOperation {
        let options = scanOptions(background: background, quick: quick, localOnly: localOnly)
        let processContext: @MainActor @Sendable () -> CarePerformance.Context = { [weak scanHealth] in
            scanHealth?.scanContext ?? .init()
        }
        let source = options.includeUpdates && includeBrew ? brew : nil
        return { [applications, browsers, mail, integrity, startup, leftovers, catalog, malware, trashInventory, history, advanced] scanner, progress in
            try await scanner.careScan(options: options, retry: retry, applications: applications, browsers: browsers,
                mail: mail, integrity: integrity, startup: startup, leftovers: leftovers, catalog: catalog, brew: source,
                malware: malware, trash: trashInventory, history: history, advancedStorage: advanced, isRunning: appIsRunning, isKnown: appIsKnown,
                processContext: processContext, progress: progress)
        }
    }

    func startSmartScan(replacingSelection: Bool = false, openPlanner: Bool = false, quick: Bool = false) {
        guard !locked, rulesAreCurrent() else { return }
        guard !scanOptions(background: false, quick: quick).enabledChecks.isEmpty else {
            error = quick ? "Enable a Quick Scan check in Scan Options." : "Enable at least one check in Scan Options."
            return
        }
        if !quick && maintenance.malware && maintenance.protection.refreshing {
            error = "A signature update is in progress. Wait for it to finish before including ClamAV in Smart Scan."
            return
        }
        if !replacingSelection && selectedTaskCount > 0 {
            requestedQuickScan = quick
            confirmingRescan = true
            return
        }
        continuingDeepScan = !quick && care?.options.isQuick == true
        if !quick { maintenance.resumeDeepScan = true }
        let brewEnabled = includeBrew
        // Deep always rebuilds the inventory and its keeper relationships from current options.
        if !quick { deepChecks = scanOptions(background: false).enabledChecks }
        let operation = careOperation(background: false, quick: quick)
        runScan(.overview, operation: { [self, browsers] scanner, progress in
            let result = try await operation(scanner, progress)
            let (draft, sections) = try await freezePreview()
            let retained = try result.retainedPreviewPicks(draft, from: sections, browsers: browsers, isRunning: appIsRunning)
            return (result, retained)
        }) { result, retained in
            guard self.rulesAreCurrent() else { return }
            guard result.options == self.scanOptions(background: false, quick: quick),
                  !result.options.includeUpdates || self.includeBrew == brewEnabled else {
                self.error = "Scan settings changed. Start a new Smart Scan."
                return
            }
            self.maintenance.resumeDeepScan = quick
            if !quick {
                self.maintenance.completed(result, background: false, ignoring: self.ignored)
            }
            self.accept(result)
            let original = self.previewPicks
            let hadDraft = !original.isEmpty || self.droppedOnResume > 0
            if hadDraft {
                let valid = retained.filter { original[$0.key] == $0.value }
                let dropped = original.count - valid.count + self.droppedOnResume
                self.picks[.overview] = valid
                self.previewNotice = dropped == 0 ? "Early choices rechecked. Review your selection before confirming."
                    : "Cleared \(dropped.formatted()) changed or ineligible \(dropped == 1 ? "choice" : "choices"). Review the final list before confirming."
            }
            if self.careFiles?.closing == false { self.careFiles?.finish(result, retained: retained) }
            self.showingSuggestions = openPlanner || quick || hadDraft || self.careFiles != nil
        }
    }

    func resumeCareDraft(_ draft: CareDraft) {
        resumeCareReview(quick: draft.isQuick, position: draft.position, savedID: draft.id) { scanner, result, browsers in
            try draft.resume(using: scanner, report: result, browsers: browsers, isRunning: appIsRunning)
        }
    }

    func saveStoppedPreview(replacing previous: CareDraft?) async throws {
        guard !locked, rulesAreCurrent(), let stoppedPreview else { throw CocoaError(.fileReadUnknown) }
        _ = try await stoppedPreview.save(using: scanner, options: scanOptions(background: false), replacing: previous)
    }

    func forgetStoppedPreview() {
        guard !locked else { return }
        stoppedPreview = nil
        maintenance.resumeDeepScan = false
    }

    func resumeStoppedPreview() {
        guard let draft = stoppedPreview else { return }
        resumeCareReview(quick: false, position: draft.position) { scanner, result, browsers in
            try draft.resume(using: scanner, report: result, browsers: browsers, isRunning: appIsRunning)
        }
    }

    private func resumeCareReview(quick: Bool, position: CareDraft.Position, savedID: UUID? = nil,
                                  recheck: @escaping @Sendable (CoveCore.Scanner, CareReport, BrowserStorage) throws -> CareDraft.Review) {
        guard !locked, rulesAreCurrent() else { return }
        let options = scanOptions(background: false, quick: quick, localOnly: true)
        guard !options.enabledChecks.isEmpty else { error = "Enable a local check in Scan Options first."; return }
        guard !options.includeMalware || !maintenance.protection.refreshing else {
            error = "Wait for the signature update before resuming."
            return
        }
        let operation = careOperation(background: false, quick: quick, localOnly: true)
        runScan(.overview, operation: { [browsers] scanner, progress in
            if let savedID, try await scanner.careDraft()?.id != savedID {
                throw CocoaError(.fileReadNoSuchFile, userInfo: [NSLocalizedDescriptionKey: "The saved review expired or changed. Check Smart Care again."])
            }
            let result = try await operation(scanner, progress)
            progress("Rechecking saved choices", 0)
            let checked = try recheck(scanner, result, browsers)
            return (result, checked)
        }) { result, checked in
            guard self.rulesAreCurrent(), self.scanOptions(background: false, quick: quick, localOnly: true) == options else {
                self.error = "Settings changed during the check. Review the draft again."
                return
            }
            self.accept(result)
            if savedID == nil {
                self.stoppedPreview = nil
                self.maintenance.resumeDeepScan = false
            }
            self.localDraftReport = true
            self.showingSuggestions = true
            self.previewNotice = checked.notice
            self.careFiles = CareFileSession(sections: result.cleanup.sections, options: options, picks: checked.picks,
                                             date: result.date, position: position)
        }
    }

    func retryCheck(_ tool: CareTool) {
        guard !locked, rulesAreCurrent(), let original = care,
              original.checks.contains(where: { $0.id == tool && $0.status != .off }) else { return }
        if tool == .malware && maintenance.protection.refreshing {
            error = "Wait for the signature update to finish before retrying."
            return
        }
        let operation = careOperation(background: scheduledReport, quick: original.options.isQuick, localOnly: localDraftReport, retry: (original, tool))
        let selected = picks[.overview] ?? [:]
        let brewEnabled = includeBrew
        retrying = tool
        coverageNotice = nil
        runScan(.overview, operation: { scanner, progress in
            let refreshed = try await operation(scanner, progress)
            return (refreshed, refreshed.retainedPicks(selected, from: original))
        }) { result, retained in
            guard self.rulesAreCurrent(), self.care?.date == original.date else { return }
            guard self.scanOptions(background: self.scheduledReport, quick: original.options.isQuick, localOnly: self.localDraftReport) == result.options,
                  tool != .updates || self.includeBrew == brewEnabled else {
                self.error = "Scan settings changed. Start a new Smart Scan."
                return
            }
            let count = self.selectedTaskCount
            let helpers = self.selectedHelpers
            let upgrades = self.selectedUpgrades
            let refresh = self.refreshDefinitions
            self.care = result
            self.picks[.overview] = retained
            if !tool.retryGroup.contains(.startup) { self.selectedHelpers = helpers }
            if tool != .updates { self.selectedUpgrades = upgrades }
            self.refreshDefinitions = refresh && self.canRefreshSignatures
            self.acceptChecks(result, tool: tool)
            self.maintenance.revised(result, ignoring: self.ignored)
            let dropped = count - self.selectedTaskCount
            let status = result.checks.first { $0.id == tool }?.status
            let note = (status == .complete ? "Check completed" : "Still incomplete") + " · " + tool.rawValue
            let removed = dropped == 1 ? "1 selection" : "\(dropped) selections"
            self.coverageNotice = dropped > 0 ? "\(note). Cleared \(removed) for review." : note
        }
    }

    func accept(_ result: CareReport, background: Bool = false) {
        scheduledReport = background
        localDraftReport = false
        showingCoverage = false
        coverageNotice = nil
        care = result
        careCategory = result.checks.first { $0.status != .off }?.category ?? .cleanup
        showingSuggestions = false
        showingSummary = true
        acceptChecks(result)
    }

    private func acceptChecks(_ result: CareReport, tool: CareTool? = nil) {
        if tool == nil || tool == .updates, let check = result.updates, check.date > (updates?.date ?? .distantPast) {
            updates = check
            maintenance.checkedVersions(check)
        }
        if tool == nil || tool == .malware {
            if let report = result.malware { acceptMalware(report) }
            else if result.options.includeMalware { maintenance.protection.history.record(.quick, failed: true) }
        }
        if tool == nil || tool == .integrity, let report = result.integrity,
           report.date > (integrityReport?.date ?? .distantPast) { integrityReport = report }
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

    func scanLibrary(dates: Range<Date>? = nil, continuing previous: LibraryScan? = nil, originalsOnly: Bool = false) {
        let selected = previous == nil ? [] : libraryPicks
        runScan(.photos) { _, progress in
            try await LibraryScan.scan(dates: dates, continuing: previous, selected: selected,
                                       originalsOnly: originalsOnly, progress: progress)
        } receive: {
            self.libraryScan = $0.scan
            self.libraryPicks = $0.selected
        }
    }

    func savePhotoDraft(_ draft: PhotoDraft?) {
        guard let scan = libraryScan else { return }
        runScan(.photos) { [libraryPicks] scanner, progress in
            progress("Saving private Photos draft", 0)
            try await scan.saveDraft(using: scanner, selected: libraryPicks, replacing: draft)
        } receive: { _ in }
    }

    func resumePhotoDraft(_ draft: PhotoDraft) {
        guard libraryScan == nil else { return }
        runScan(.photos) { scanner, progress in
            try await LibraryScan.resume(draft, using: scanner, progress: progress)
        } receive: {
            self.libraryScan = $0.scan
            self.libraryPicks = $0.selected
        }
    }

    func showPhotos(_ filter: PhotoFilter, number: Int) {
        guard let scan = libraryScan else { return }
        runScan(.photos) { [libraryPicks] _, progress in
            progress("Checking matching photos", 0)
            return try await scan.filtered(filter, number: number, selected: libraryPicks)
        } receive: { self.libraryScan = $0 }
    }

    func reviewPhotos() {
        guard let scan = libraryScan, !libraryPicks.isEmpty else { return }
        runScan(.photos) { [libraryPicks] _, progress in
            progress("Rechecking selections and retained copies", 0)
            return try await scan.review(selected: libraryPicks)
        } receive: {
            if self.page == .photos, self.libraryPicks == $0.matches { self.photoReview = $0 }
        }
    }

    func removePhotos(_ ids: Set<String>, from scan: LibraryScan) {
        guard photoReview?.matches == ids, !moving, !scanning, scan.id == libraryScan?.id,
              !ids.isEmpty, ids == libraryPicks else { return }
        reviewingPhotos = false
        beginOperation("Verifying images with Apple Photos")
        Task {
            do {
                try await scan.delete(selected: ids, using: scanner)
                libraryScan = nil
                libraryPicks.removeAll()
                phase = "Rechecking remaining photo groups"
                do { libraryScan = try await scan.continuing(afterRemoval: ids) }
                catch { self.error = "Photos confirmed removal. The remaining review changed or is unavailable. Rescan or resume your saved draft." }
                await finish([ActivityRecord(.photos, title: "\(ids.count) \(ids.count == 1 ? "image" : "images") in Apple Photos")])
                if libraryScan != nil { page = .photos }
            } catch {
                moving = false
                startedAt = nil
                diskBefore = nil
                if error is PhotoLibrary.Submission {
                    libraryScan = nil
                    libraryPicks.removeAll()
                    self.error = error.localizedDescription
                } else {
                    self.error = "Removal stopped before submission. Check the draft and current Photos access. \(error.localizedDescription)"
                }
            }
        }
    }

    func scanCloud(_ folder: URL? = nil, restoring draft: CloudDraft? = nil) {
        guard rulesAreCurrent() else { return }
        cloudMessage = nil
        runScan(.cloud) { [cloud] scanner, progress in
            try cloud.scan(folder, ignoring: scanner.ignored, progress: progress)
        } receive: { report in
            guard self.rulesAreCurrent() else { return }
            self.cloudReport = report
            if let draft {
                self.restoredCloud = draft
                self.cloudMessage = "Restored \(draft.restore(report).count) of \(draft.count) marks. Compare local contents again if needed."
            }
        }
    }

    func scanGoalDownloads() {
        guard !locked, rulesAreCurrent(), let goal = maintenance.cleanupGoal else { return }
        maintenance.refreshGoal()
        guard (maintenance.remainingGoal ?? 0) > 0 else { return }
        maintenance.goalDownloads = nil
        runScan(.cloud) { [cloud, home = maintenance.home, cleanup = care?.cleanup, picks, explorerSelection] scanner, progress in
            let selected = Set(picks.values.flatMap { $0.keys } + explorerSelection.selected.map(\.url))
            return try cloud.scanForGoal(goal, home: home, cleanup: cleanup, selected: selected,
                                         ignoring: scanner.ignored, progress: progress)
        } receive: {
            self.maintenance.refreshGoal()
            guard self.maintenance.remainingGoal != nil,
                  self.maintenance.cleanupGoal?.start.date == $0.goalStart, self.rulesAreCurrent() else {
                self.cloudReport = nil
                self.error = "The goal, volume or exclusions changed. Check space and scan downloads again."
                return
            }
            self.maintenance.goalDownloads = ($0.date, $0.total.eligible, $0.skipped, $0.total.guided)
            self.cloudReport = $0
        }
    }

    private(set) var manualScanID: UUID?

    func scanMalware(_ scope: MalwareScope, resuming: WatchBatch? = nil, reviewing alert: BackgroundProtection.Alert? = nil,
                     monitoring: Bool = false, continueManual: Bool = false) {
        guard !locked, !maintenance.protection.refreshing, rulesAreCurrent() else { return }
        protectionNotice = nil
        let rules = ignored
        let target = ProtectionCoverage.Target(scope)
        let manual = !monitoring && (target == nil || target == .quick) && alert == nil && resuming == nil
        let saved = maintenance.protection.checkpoint
        if manual, (saved != nil && !continueManual || continueManual && saved?.action != .init(scope)) {
            error = "Resume or discard the paused scan in Malware Scan before starting another."
            return
        }
        let session = UUID()
        if manual {
            manualScanID = session
            maintenance.protection.unfinished = .init(scope)
        }
        if let target { maintenance.protection.coverage.record(target, .interrupted) }
        runScan(.malware, failed: {
            if let target { self.maintenance.protection.coverage.record(target, .failed) }
            self.maintenance.protection.history.record(.init(scope), failed: true)
            self.maintenance.protection.inspect(self.malware)
        }) { [malware] scanner, progress in
            if manual {
                return try malware.manualScan(scope, ignoring: scanner.ignored, resuming: saved, checkpoint: { checkpoint in
                    try Task.checkCancellation()
                    guard IgnoreList(defaults: .standard) == rules else { throw CancellationError() }
                    Task { @MainActor in
                        guard self.manualScanID == session else { return }
                        self.maintenance.protection.checkpoint = checkpoint
                    }
                }, progress: progress)
            }
            return try malware.scan(scope, ignoring: scanner.ignored, resuming: resuming, progress: progress)
        } receive: { report in
            guard self.rulesAreCurrent(), self.ignored == rules else { return }
            if let alert {
                guard self.maintenance.coverageTargets.contains(alert.target) else { return }
                self.maintenance.recordReview(alert, report: report, workspace: self)
            }
            if manual && !report.needsRetry { self.maintenance.protection.forgetScan() }
            if let target { self.maintenance.completedRescan(target, report: report) }
            self.acceptMalware(report)
        }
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
        guard rulesAreCurrent() else { return }
        runScan(.integrity) { [applications, integrity] scanner, progress in
            try integrity.scan(applications, ignoring: scanner.ignored, progress: progress)
        } receive: { if self.rulesAreCurrent() { self.integrityReport = $0 } }
    }

    func checkUpdates(resuming: Bool = false, step: CareItinerary.Step? = nil) {
        guard rulesAreCurrent() else { return }
        let source = includeBrew ? brew : nil
        runScan(.updates) { [applications, catalog, includeStore, includePublishers, excluded = maintenance.ignoredUpdates] scanner, progress in
            try await UpdateCheck.run(apps: applications, catalog: catalog, brew: source, includeStore: includeStore,
                                       includePublishers: includePublishers, excluding: excluded,
                                       ignoring: scanner.ignored, progress: progress)
        } receive: {
            guard self.rulesAreCurrent() else { return }
            self.updates = $0
            self.maintenance.checkedVersions($0)
            if let step {
                guard let item = self.visibleUpdates?.rows.compactMap(\.installable).first(where: step.matches),
                      item.enabled(brew: self.includeBrew, publishers: self.includePublishers),
                      let queue = UpdateQueue([item]) else {
                    self.error = "The exact saved update isn’t eligible. Check enabled sources, compatibility and versions."
                    return
                }
                self.toolRequest = ToolRequest(action: .upgrade(queue), step: step.id)
            } else if resuming && self.page == .updates {
                self.reviewRemaining($0)
            } else if self.pendingUpdates.manualCount > 0 {
                self.pendingUpdates.confirmManual(self.maintenance.visible($0).rows)
            }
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
        if !deepChecks.isEmpty || destination == .cloud {
            deepControl = CarePacing { [weak self] waiting, limited in
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.token == id, !self.stoppingSmartScan else { return }
                    // A late load reading cannot revoke a worker's pause acknowledgement.
                    if waiting && self.deepPaused && !self.deepWaiting {
                        self.deepWaiting = true
                        self.noteControl()
                    }
                    if self.deepLimited != limited { self.deepLimited = limited }
                }
            }
        }
        let checks = destination == .activity ? FileUseChecks() : nil
        fileChecks = checks
        #if DEBUG
        let observer = scanWorkerExited
        let progressHook = progressProbe
        #endif
        let job = Task.detached(priority: deepControl == nil ? .userInitiated : .utility) { [self, scanner, deepControl] in
            #if DEBUG
            defer { observer?() }
            #endif
            var active = scanner
            if destination == .overview || destination == .space {
                let buffer = OSAllocatedUnfairLock(initialState: CarePreviews())
                active.onPreview = { [weak self] preview in
                    guard !Task.isCancelled, buffer.withLock({ $0.enqueue(preview) }) else { return }
                    DispatchQueue.main.async { [weak self] in self?.deliver(buffer, for: id) }
                }
            }
            let progress: @Sendable (String, Int) -> Void = { phase, count in
                guard !Task.isCancelled, deepControl?.shouldPublish(phase, count) != false else { return }
                // FIFO delivery keeps a late count from replacing the next phase.
                DispatchQueue.main.async { [self] in
                    guard self.token == id, !self.recheckingPreview, !self.stoppingSmartScan else { return }
                    // The sheet has its own status. Suppress intermediate redraws underneath it.
                    if self.careFiles != nil, self.phase == phase, self.count > 0, count > self.count { return }
                    if self.phase != phase { self.phase = phase }
                    if self.count != count { self.count = count }
                }
                #if DEBUG
                progressHook?(phase, count)
                #endif
            }
            if let checks {
                return try await FileUseChecks.$current.withValue(checks) { try await operation(active, progress) }
            }
            return try await CarePacing.$current.withValue(deepControl) { try await operation(active, progress) }
        }
        scanTask = Task {
            let result = await withTaskCancellationHandler {
                await job.result
            } onCancel: { job.cancel() }
            guard token == id else { return }
            if stoppingSmartScan {
                if let resuming { _ = await resuming.result }
                await stoppingReview?.waitForWorker()
                stoppingReview = nil
                if let preparingPreview { stoppedPreview = await preparingPreview.value }
                guard token == id else { return }
                retrying = nil
                finishScan()
                scanNotice = ScanNotice(page: destination, cancelled: true)
                return
            }
            do {
                receive(try result.get())
                if page != destination { scanNotice = ScanNotice(page: destination, cancelled: false) }
            }
            catch { if !(error is CancellationError) { failed?(); self.error = error.localizedDescription } }
            retrying = nil
            finishScan()
        }
    }

    // Bound main-thread time even when a scanner produces pages faster than the view can paint.
    private func deliver(_ buffer: OSAllocatedUnfairLock<CarePreviews>, for id: UUID) {
        guard token == id, !stoppingSmartScan else { return }
        if deepPaused || resuming != nil {
            // Keep queued pages intact while paused. Stop invalidates this delivery token.
            resumeDelivery = { [weak self] in
                self?.deliver(buffer, for: id)
            }
            return
        }
        let budget = deepControl?.previewBudget() ?? (pages: 8, delayMS: 8)
        let deadline = ContinuousClock.now + .milliseconds(careFiles == nil ? 2 : 1)
        let visible = careFiles?.filter.category.map { Set([$0]) }
            ?? Set(previewGroups.filter { $0.expanded && $0.onScreen }.map(\.id))
        for _ in 0..<budget.pages {
            guard let event = buffer.withLock({ $0.next(visible: visible) }) else { break }
            switch event {
            case .check(let reading):
                previewChecks.append(reading)
            case .review(let page):
                guard !deepChecks.isEmpty, !recheckingPreview || deepPaused else { continue }
                careFiles?.append(page)
                if let group = previewGroups.first(where: { $0.id == page.id }) {
                    group.append(page)
                } else {
                    let group = PreviewGroup(page.id)
                    group.append(page)
                    previewGroups.append(group)
                }
            case .space(let reading):
                if reading.files > (previewSpace?.files ?? 0) { previewSpace = reading }
            }
            if ContinuousClock.now >= deadline { break }
        }
        if buffer.withLock({ $0.needsDelivery() }) {
            DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(budget.delayMS)) { [weak self] in
                self?.deliver(buffer, for: id)
            }
        }
    }

    private func finishScan() {
        if let review = careFiles, review.date == nil { dismissReview() }
        fileChecks = nil
        manualScanID = nil
        continuingDeepScan = false
        stoppingSmartScan = false
        token = nil
        previewChecks = []
        deepChecks = []
        deepControl = nil
        resumeDelivery = nil
        deepPaused = false
        deepLimited = false
        deepWaiting = false
        resuming = nil
        droppedOnResume = 0
        previewGroups = []
        previewSelection = PreviewSelection()
        previewPosition = .init()
        preparingPreview = nil
        recheckingPreview = false
        previewSpace = nil
        scanTask = nil
        busy = nil
        noteControl()
        startedAt = nil
    }

    func reviewQuickResults() {
        guard continuingDeepScan, busy == .overview, care?.options.isQuick == true else { return }
        page = .overview
        showingSummary = true
        showingSuggestions = true
        cancel()
    }

    func cancel() {
        guard let busy = self.busy, !stoppingSmartScan else { return }
        if busy == .cloud || busy == .duplicates || busy == .similar { stoppingSmartScan = true }
        if busy == .overview {
            stoppingSmartScan = true
            noteControl()
            stoppingReview = careFiles
            stoppingReview?.flush(in: self)
            stoppingReview?.stop()
            if let review = stoppingReview {
                Task {
                    // Give the acknowledgement a frame, then leave the dashboard locked until all joins finish.
                    try? await Task.sleep(for: .milliseconds(50))
                    if stoppingSmartScan, careFiles === review { dismissReview() }
                }
            }
        }
        scanTask?.cancel()
        deepControl?.setPaused(false)
        resuming?.cancel()
        if busy == .overview, !deepChecks.isEmpty {
            let marks = careFiles?.selection.picks ?? previewPicks
            if !marks.isEmpty {
                let position = careFiles?.currentPosition ?? previewPosition
                let sections = careFiles?.sections ?? previewSections
                preparingPreview = Task.detached(priority: .userInitiated) {
                    CareDraft.Stopped(position: position, picks: marks, sections: sections)
                }
            }
        }
        if manualScanID != nil {
            finishScan()
            protectionNotice = maintenance.protection.checkpoint == nil
                ? "Paused before the first batch finished. Resume will start at the beginning."
                : "Paused. Resume rechecks the saved position and repeats any unfinished batch."
            return
        }
        if let retrying {
            coverageNotice = "\(retrying.rawValue) retry cancelled. Previous results and selections kept."
            self.retrying = nil
        }
        // A cancelled file comparison may still be unwinding. Keep review actions locked until it ends.
        if busy == .overview || busy == .cloud || busy == .duplicates || busy == .similar { return }
        finishScan()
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

    private(set) var canPauseCleanup = false

    private func prepareJournal(_ total: Int, files: TrashPlan? = nil, request: ToolRequest? = nil) async -> CleanupJournal? {
        await loadHistory()
        let source = page.rawValue
        let journal = await Task.detached(priority: .userInitiated) { [history] () -> CleanupJournal? in
            do {
                let bulk: BulkCleanup?
                if let files, files.supportsResume {
                    guard total <= BulkCleanup.capacity else { return nil }
                    bulk = try BulkCleanup(groups: CleanupRetry.trash(files, results: nil), planned: total)
                } else { bulk = try request?.checkpoint() }
                let resume = request?.retry.flatMap { $0.remaining ? $0.group : nil }
                return try history?.startBatch(source: source, planned: total, bulk: bulk, resuming: resume)
            } catch { return nil }
        }.value
        canPauseCleanup = journal?.resumable == true && (request?.retry?.remaining == true || (request?.bulkCount ?? total) == total)
        if journal == nil {
            operationStop = nil
            moving = false
            runningTasks = false
            permanentlyDeleting = false
            updatingApps = false
            moveTotal = nil
            startedAt = nil
            error = "Couldn’t save the cleanup review. Nothing changed. Check Activity and free space, or rescan and choose fewer items. Up to 4,096 untouched items can be saved."
        }
        return journal
    }

    func dismissInterruption() {
        guard let history, !locked else { return }
        moving = true
        phase = "Updating activity"
        Task {
            self.history = await history.acknowledgingInterruption()
            moving = false
        }
    }

    func confirm(_ plan: TrashPlan) {
        guard self.plan?.id == plan.id, !moving, !scanning else { return }
        self.plan = nil
        guard rulesAreCurrent() else { return }
        let total = plan.files.count
        let stop = OSAllocatedUnfairLock(initialState: false)
        operationStop = stop
        beginOperation("Moving \(total.formatted()) \(total == 1 ? "file" : "files") to Trash", total: total)
        Task {
            guard let journal = await prepareJournal(total, files: plan) else { return }
            let stopping: @Sendable () -> Bool = { journal.shouldPause || stop.withLock { $0 } }
            let checks = FileUseChecks(shouldStop: stopping)
            fileChecks = checks
            let (results, holders) = await Task.detached(priority: .userInitiated) { [self, ignored] in
                let entries = CleanupJournal.$current.withValue(journal) {
                    FileUseChecks.$current.withValue(checks) {
                        plan.moveRecording(ignoring: ignored, shouldStop: stopping, record: journal.record) { number in
                            Task { @MainActor in if operationStop != nil { count = max(count, number) } }
                        }
                    }
                }
                return (entries, checks.blockingApps)
            }.value
            blockingApps.removeAll()
            for record in results where record.fileUseFailure == .inUse {
                blockingApps[record.id] = record.detail.flatMap { holders[$0] }
            }
            await finish(results, skipped: total - results.count, journal: journal, trashPlan: plan)
        }
    }

    func dismissSkippedItems(_ group: CleanupRetry) {
        guard !locked, let history else { return }
        beginOperation("Dismissing skipped items")
        Task {
            self.history = await history.dismissingRetries(Set(group.items.map(\.id)))
            for item in group.items { blockingApps[item.id] = nil }
            moving = false
            startedAt = nil
        }
    }

    var explorerCapacity: Int {
        max(0, BulkCleanup.explorerCapacity - (history?.remaining.reduce(0) { $0 + $1.remaining } ?? 0))
    }

    func queueExplorer(_ marks: ExplorerSelection) async throws {
        guard !locked, rulesAreCurrent() else { throw CocoaError(.fileReadUnknown) }
        beginOperation("Saving Explorer review")
        defer { moving = false; startedAt = nil }
        await loadHistory()
        guard let history else { throw CocoaError(.fileReadUnknown) }
        self.history = try await history.queuingExplorer(marks, using: scanner)
        queueFilter = .init()
    }

    func dismissRemaining(_ id: UUID) {
        guard !locked, let history else { return }
        beginOperation("Forgetting remaining selection")
        Task {
            self.history = await history.dismissingRemaining(id)
            moving = false
        }
    }

    private func available(_ group: CleanupRetry, remaining: Bool) -> Bool {
        if remaining { return history?.containsRemaining(group) == true }
        return cleanupRetries.contains { $0.id == group.id && Set(group.items.map(\.id)).isSubset(of: $0.items.map(\.id)) }
    }

    func reviewSkippedItems(_ group: CleanupRetry, remaining: Bool = false) {
        guard !locked, rulesAreCurrent(), available(group, remaining: remaining) else { return }
        let folders = maintenance.folders
        runScan(.activity) { [history, applications, ignored] _, progress in
            if remaining {
                progress("Rechecking remaining items and retained copies", 0)
                let review = try group.review(ignoring: ignored, history: history, applications: applications,
                                              isRunning: appIsRunning, isKnown: appIsKnown,
                                              xcodeIsBusy: xcodeIsBusy, smartFolders: folders)
                return review.map { (review: $0, blocker: nil as CleanupBlocker?) }
            }
            progress("Rechecking skipped items and file use", 0)
            return try group.checkedReview(ignoring: ignored, history: history, applications: applications,
                                           isRunning: appIsRunning, isKnown: appIsKnown,
                                           xcodeIsBusy: xcodeIsBusy, smartFolders: folders)
        } receive: { [self] checked in
            guard page == .activity, rulesAreCurrent(), !reviewing else { return }
            guard available(group, remaining: remaining) else {
                error = "This reminder expired or was resolved. Run a new scan in the original tool."
                return
            }
            guard let checked else {
                let next = remaining || !group.canRescanPaths ? "Check the original tool and try again."
                    : "Use Rescan Paths to start a new selection or run a fresh scan in the original tool."
                error = "No items are ready. They may still be busy, changed or protected. \(next) Nothing was moved."
                return
            }
            toolRequest = .review(checked.review, for: group, smartFolders: folders, blocker: checked.blocker, remaining: remaining)
        }
    }

    func rescanSkippedItems(_ group: CleanupRetry) {
        guard !locked, rulesAreCurrent(), let destination = group.fileScope?.page,
              cleanupRetries.contains(where: { $0.id == group.id }) else { return }
        let folders = maintenance.folders
        runScan(.activity) { [ignored] _, progress in
            progress("Scanning skipped paths", 0)
            return try group.rescan(home: FileManager.default.homeDirectoryForCurrentUser,
                                    ignoring: ignored, smartFolders: folders)
        } receive: { [self] report in
            guard page == .activity, rulesAreCurrent(), !reviewing else { return }
            guard available(group, remaining: false) else {
                error = "This reminder expired or was resolved. Run a new scan in the original tool."
                return
            }
            guard let report, folders == maintenance.folders else {
                error = "No eligible files found at the skipped paths. Check the folder settings or open \(destination.rawValue) to scan again."
                return
            }
            review(report)
        }
    }

    func saveTasks(_ request: ToolRequest) {
        guard request.id == toolRequest?.id, !moving, !scanning, case .smart(let plan) = request.action,
              plan.mixed, rulesAreCurrent(), !request.conflicts(with: ignored) else { return }
        toolRequest = nil
        beginOperation("Saving Smart Care plan")
        Task {
            await loadHistory()
            defer { moving = false; startedAt = nil }
            guard let history, history.itinerary == nil else {
                error = "Finish or forget the current plan in Activity before saving another."
                return
            }
            do {
                self.history = try await history.planning(plan, before: diskBefore?.reading)
                clearTaskSelection()
                page = .activity
            } catch { self.error = "Couldn’t save all tasks. Check existing queues and available space. Nothing ran." }
        }
    }

    func forgetTasks() {
        guard !locked, let history else { return }
        beginOperation("Forgetting Smart Care reminders")
        Task {
            defer { moving = false; startedAt = nil }
            do { self.history = try await history.reservingStep(nil) }
            catch { self.error = "Unable to forget this plan safely." }
        }
    }

    func reviewStep(_ step: CareItinerary.Step) {
        guard !locked, rulesAreCurrent(), history?.itinerary?.steps.contains(where: {
            $0.id == step.id && $0.state == .pending
        }) == true else { return }
        switch step.kind {
        case .startupOff:
            runScan(.activity) { [startup] _, _ in
                try startup.scan().items.first(where: step.matches)
            } receive: { item in
                guard let item, !self.ignored.overlaps(item.url) else {
                    self.error = "The helper changed or is no longer eligible. Check Background Items."
                    return
                }
                self.toolRequest = ToolRequest(action: .startup(item, enabled: false), step: step.id)
            }
        case .definitions:
            guard canRefreshSignatures, malware.installed, malware.canUpdate,
                  let plan = CarePlan(cleanup: nil, helpers: [], refresh: true, upgrades: []) else {
                error = "Check ClamAV and FreshClam availability in Protection."
                return
            }
            toolRequest = ToolRequest(action: .smart(plan), step: step.id)
        case .upgrade:
            checkUpdates(step: step)
        default: break
        }
    }

    func confirm(_ request: ToolRequest, quitTargets: [String: UpdateQuitTarget] = [:], approveBlocker: Bool = false) {
        guard toolRequest?.id == request.id, !moving, !scanning else { return }
        toolRequest = nil
        guard rulesAreCurrent() else { return }
        guard approveBlocker == (request.retry?.blocker != nil) else {
            error = "Review the blocking app and confirm again. Nothing was changed."
            return
        }
        if let id = request.step {
            guard let step = history?.itinerary?.steps.first(where: { $0.id == id && $0.state == .pending }) else {
                error = "This step is no longer available."
                return
            }
            let eligible: Bool
            switch request.action {
            case .startup(let item, let enabled):
                eligible = !enabled && step.matches(item) && !ignored.overlaps(item.url)
            case .smart(let plan): eligible = step.kind == .definitions && plan.refresh && plan.count == 1
            case .upgrade(let queue): eligible = queue.items.count == 1 && queue.items.allSatisfy(step.matches)
            default: eligible = false
            }
            guard eligible else { error = "The task changed. Check the original tool."; return }
        }
        if let retry = request.retry, !available(retry.group, remaining: retry.remaining) || retry.smartFolders.map({ $0 != maintenance.folders }) == true {
            error = "The saved selection changed. Review Activity again."
            return
        }
        if request.conflicts(with: ignored) {
            error = "Your selection overlaps the Ignore List. No changes were made. Scan again."
            return
        }
        let total: Int?
        switch request.action {
        case .retryFiles(let plan, _): total = plan.files.count
        case .smart(let plan):
            if request.step != nil {
                guard plan.count == 1, plan.refresh, canRefreshSignatures, malware.installed, malware.canUpdate else {
                    error = "Signature refresh is no longer available."
                    return
                }
                total = 1
                break
            }
            if request.splitRequired {
                error = "Save mixed tasks in Activity and confirm each step separately."
                return
            }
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
            let eligible = visibleUpdates?.rows.compactMap(\.installable) ?? []
            guard queue.items.allSatisfy({ $0.enabled(brew: includeBrew, publishers: includePublishers) && eligible.contains($0) }) else {
                error = "The update selection changed. Check for updates again."
                return
            }
            updatingApps = true
            total = queue.items.count
        case .advanced(let items), .leftovers(let items), .mail(let items), .ai(let items), .browser(let items), .xcode(let items):
            total = items.count
        case .cloud(let files):
            guard let cloudReport, !files.isEmpty, files.allSatisfy(\.canRelease),
                  Set(files.map(\.url)).count == files.count, Set(files).isSubset(of: cloudReport.files) else {
                error = "The download selection changed. Scan cloud storage again."
                return
            }
            if let start = cloudReport.goalStart {
                maintenance.refreshGoal()
                guard maintenance.cleanupGoal?.start.date == start, (maintenance.remainingGoal ?? 0) > 0 else {
                    error = "Your goal changed, was reached or can’t be measured. No downloads were removed."
                    return
                }
            }
            total = files.count
        case .restore(let receipts): total = receipts.count
        case .manageApps(let plan): total = plan.items.count
        case .uninstall(_, let extras): total = extras.count + 1
        default: total = nil
        }
        if total != nil { operationStop = OSAllocatedUnfairLock(initialState: false) }
        var followUpID: UUID?
        if case .restore(let receipts) = request.action, let session = cleanupSession, session.covers(receipts, in: history) {
            followUpID = session.id
        }
        beginOperation(request.progress, total: total)
        if case .manageApps(let plan) = request.action, !plan.isReset, !plan.isLeftovers {
            removals.forgetInstallations(plan.apps)
        }
        if case .uninstall(let app, _) = request.action { removals.forgetInstallations([app]) }
        let stop = operationStop
        Task {
            if let id = request.step {
                do {
                    guard let history else { throw CocoaError(.fileReadUnknown) }
                    self.history = try await history.reservingStep(id)
                } catch {
                    operationStop = nil
                    updatingApps = false
                    moving = false
                    startedAt = nil
                    self.error = "The plan changed or couldn’t be saved. No task ran."
                    return
                }
            }
            let journal: CleanupJournal?
            if let total {
                guard let log = await prepareJournal(total, request: request) else { return }
                journal = log
            } else { journal = nil }
            if let queue = request.updateQueue {
                if request.step == nil { pendingUpdates.begin(queue) }
                updateRun = UpdateRun(queue: queue)
            }
            let quit: UpdateQueue.Quit = { [applications] item in
                await quitTargets[item.id]?.request(item, applications: applications)
            }
            let change: UpdateQueue.Change = { [self] item, result in
                await noteUpdate(item, result: result)
            }
            let stopping: @Sendable () -> Bool = { journal?.shouldPause == true || stop?.withLock { $0 } == true }
            let checks = FileUseChecks(shouldStop: stopping)
            fileChecks = checks
            let (results, holders, quitIssue) = await Task.detached(priority: .userInitiated) {
                [self, history, applications, leftovers, xcode, docker, brew, cloud, startup, browsers, models, mail, privacy, advanced, ignored, malware] in
                let progress: @Sendable (Int, String) -> Void = { [self] number, stage in
                    Task { @MainActor in
                        guard operationStop != nil, number >= count, stop?.withLock({ !$0 }) == true else { return }
                        phase = updatingApps ? "Checking and updating \(stage)" : stage
                        count = number
                    }
                }
                let record: @Sendable (ActivityRecord) -> Void = { result in
                    journal?.record(result)
                }
                let batch = ToolBatch(shouldStop: stopping) { receipt in
                    record(.tool(receipt))
                    progress(journal?.count ?? 0, request.progress)
                }
                func process<Item>(_ items: [Item], _ run: (Item) -> [ActivityRecord]) -> [ActivityRecord] {
                    var results = [ActivityRecord]()
                    for item in items {
                        if stopping() { break }
                        for entry in run(item) {
                            record(entry)
                            results.append(entry)
                        }
                        progress(results.count, request.progress)
                    }
                    return results
                }
                func execute() async -> [ActivityRecord] {
                    switch request.action {
                    case .retryFiles(let plan, _):
                        return plan.moveRecording(ignoring: ignored, shouldStop: stopping, record: record) {
                            progress($0, request.progress)
                        }
                    case .smart(let plan):
                        return await plan.execute(ignoring: ignored, browsers: browsers, xcode: xcode, mail: mail,
                                          startup: startup, malware: malware, brew: brew,
                                          isRunning: appIsRunning, xcodeIsBusy: xcodeIsBusy,
                                          quit: quit, change: change, shouldStop: stopping, record: record, progress: progress)
                    case .advanced(let items):
                        return process(items) { advanced.clean([$0], ignoring: ignored, isRunning: appIsRunning).map(ActivityRecord.tool) }
                    case .mail(let items):
                        return process(items) { mail.clean([$0], isRunning: appIsRunning).map(ActivityRecord.tool) }
                    case .restore(let receipts):
                        return process(TrashRecovery.restoreOrder(receipts)) { TrashRecovery.restore([$0], ignoring: ignored) }
                    case .manageApps(let plan):
                        return applications.execute(plan, isRunning: appIsRunning, batch: batch).map(ActivityRecord.tool)
                    case .ai(let items):
                        return process(items) { models.clean([$0], isRunning: appIsRunning).map(ActivityRecord.tool) }
                    case .privacy(let declaration):
                        do {
                            try privacy.reset(declaration)
                            return [.privacy(declaration, error: nil)]
                        } catch { return [.privacy(declaration, error: error.localizedDescription)] }
                    case .browser(let items):
                        return process(items) { browsers.clean([$0], isRunning: appIsRunning).map(ActivityRecord.tool) }
                    case .cloud(let files):
                        return process(files) { cloud.release([$0]).map(ActivityRecord.cloud) }
                    case .startup(let item, let enabled):
                        do {
                            try startup.setEnabled(enabled, for: item)
                            return [.startup(item, enabled: enabled, error: nil)]
                        } catch { return [.startup(item, enabled: enabled, error: error.localizedDescription)] }
                    case .upgrade(let queue):
                        return await queue.install(using: brew, isRunning: appIsRunning, quit: quit, change: change,
                                            shouldStop: stopping, onResult: record, progress: progress)
                    case .leftovers(let items):
                        return leftovers.clean(items, isKnown: appIsKnown, batch: batch).map(ActivityRecord.tool)
                    case .uninstall(let app, let extras):
                        return applications.uninstall(app, extras: extras, isRunning: appIsRunning, batch: batch).map(ActivityRecord.tool)
                    case .xcode(let items):
                        return process(items) { xcode.clean([$0], isBusy: xcodeIsBusy).map(ActivityRecord.tool) }
                    case .docker(let report):
                        do { return [.docker(reclaimed: try docker.prune(report), error: nil)] }
                        catch { return [.docker(reclaimed: nil, error: error.localizedDescription)] }
                    }
                }
                func runReviewed() async -> ([ActivityRecord], String?) {
                    guard let retry = request.retry, let blocker = retry.blocker else { return (await execute(), nil) }
                    progress(0, "Verifying \(blocker.name) and the open item…")
                    do {
                        guard !stopping(), retry.total == 1, retry.reviewed == 1,
                              let fresh = try retry.group.checkedReview(ignoring: ignored, history: history,
                                  applications: applications, isRunning: appIsRunning, isKnown: appIsKnown,
                                  xcodeIsBusy: xcodeIsBusy, smartFolders: retry.smartFolders ?? []),
                              let current = fresh.blocker, blocker.matches(current), !stopping() else {
                            return ([], "The item or its blocking app changed. Review it again. Nothing was moved.")
                        }
                    } catch { return ([], error.localizedDescription) }
                    progress(0, "Waiting for \(blocker.name) to quit…")
                    guard let receipt = await blocker.quit(approved: approveBlocker) else {
                        return ([], "Couldn’t confirm that \(blocker.name) quit. Nothing was moved. If it closes later, reopen it manually.")
                    }
                    // Each tool still validates identity, eligibility and file use immediately before moving.
                    let entries = stopping() ? [] : await execute()
                    progress(entries.count, "Reopening \(blocker.name)…")
                    let reopened = await receipt.reopen()
                    return (entries, reopened ? nil : "Couldn’t verify reopening \(blocker.name). Check the app before opening it manually.")
                }
                let (results, issue) = await CleanupJournal.$current.withValue(journal) {
                    await FileUseChecks.$current.withValue(checks) { await runReviewed() }
                }
                return (results, checks.blockingApps, issue)
            }.value
            var checked = [String: String]()
            if case .restore(let receipts) = request.action {
                for file in receipts { checked[file.original.path] = file.trashed.path }
            }
            blockingApps.removeAll()
            for record in results where record.fileUseFailure == .inUse {
                guard let path = record.detail else { continue }
                let parent = URL(filePath: path).deletingLastPathComponent().path
                blockingApps[record.id] = holders[checked[path] ?? path] ?? holders[parent]
            }
            operationStop = nil
            updateRun = nil
            updatingApps = false
            if let refresh = results.first(where: { $0.kind == .definitions }) {
                maintenance.protection.didRefresh(workspace: self, issue: refresh.failure)
            }
            if case .manageApps(let plan) = request.action, let removal = plan.apps.first?.removed,
               results.count == plan.items.count, results.allSatisfy({ !$0.failed }) {
                removals.dismiss(removal)
            }
            var outstanding = [String]()
            var goal: Int64?
            if request.step == nil, case .smart(let plan) = request.action, let care {
                outstanding = followUp(for: care, plan: plan)
                goal = plan.goal
            }
            await finish(results, skipped: total.map { $0 - results.count } ?? 0, outstanding: outstanding, goal: goal,
                         journal: journal, followUpID: followUpID, request: request)
            if let quitIssue { error = [error, quitIssue].compactMap { $0 }.joined(separator: "\n") }
        }
    }

    func returnToTrash(_ review: TrashInterruption) {
        guard !locked, rulesAreCurrent(), let history else { return }
        beginOperation("Returning verified item to Trash")
        Task {
            do {
                self.history = try await history.returningToTrash(review, ignoring: ignored)
                maintenance.invalidateTrashReminder()
                trashRevision += 1
            } catch { self.error = error.localizedDescription }
            moving = false
            startedAt = nil
        }
    }

    func recheckTrashInterruptions() {
        guard !locked, rulesAreCurrent(), let history else { return }
        beginOperation("Rechecking interrupted deletions")
        Task {
            self.history = await history.recheckingTrash(ignoring: ignored)
            trashRevision += 1
            moving = false
            startedAt = nil
        }
    }

    func deletePermanently(_ selection: TrashDeletion) {
        guard !locked, rulesAreCurrent() else { return }
        guard page == .trash, selection.cleanupID == trashCleanupID else {
            error = "The Trash review changed. Review the files again."
            return
        }
        guard !selection.conflicts(with: ignored) else {
            error = "A selected item is protected. Rescan Trash before continuing."
            return
        }
        let stop = OSAllocatedUnfairLock(initialState: false)
        operationStop = stop
        permanentlyDeleting = true
        beginOperation("Rechecking selected Trash files", total: selection.count)
        Task {
            guard let journal = await prepareJournal(selection.count) else { return }
            let checks = FileUseChecks()
            fileChecks = checks
            let results = await Task.detached(priority: .userInitiated) { [self, ignored] in
                FileUseChecks.$current.withValue(checks) {
                    selection.execute(ignoring: ignored, journal: journal, shouldStop: { journal.shouldPause || stop.withLock { $0 } }) { number, message in
                        Task { @MainActor in
                            guard permanentlyDeleting, !stop.withLock({ $0 }), number >= count else { return }
                            phase = message
                            count = number
                        }
                    }
                }
            }.value
            operationStop = nil
            await finish(results, skipped: selection.count - results.count, journal: journal, followUpID: selection.cleanupID)
        }
    }

    func stopOperation() {
        guard let operationStop else { return }
        operationStop.withLock { $0 = true }
        self.operationStop = nil
        phase = checkingFileUse ? "Stopping the file-use check" : "Stopping after the current item"
    }

    var checkingFileUse: Bool { activeProbe != nil }

    private func finish(_ results: [ActivityRecord], skipped: Int = 0, outstanding: [String] = [], goal: Int64? = nil,
                        journal: CleanupJournal? = nil, followUpID: UUID? = nil, request: ToolRequest? = nil,
                        trashPlan: TrashPlan? = nil) async {
        operationStop = nil
        fileChecks = nil
        canPauseCleanup = false
        phase = "Saving activity"
        moveTotal = nil
        count = -1
        await loadHistory()
        let retries: [CleanupRetry] = journal?.failed == true ? [] : await Task.detached(priority: .userInitiated) { () -> [CleanupRetry] in
            if let trashPlan { return CleanupRetry.trash(trashPlan, results: results) }
            return request?.skippedItems(in: results) ?? []
        }.value
        history = await history?.adding(results, completing: journal, retries: retries, step: request?.step)
        if journal?.failed == true { error = "The cleanup log stopped saving. Check completed items in Activity before continuing." }
        let before = diskBefore?.reading
        let current = Disk()
        maintenance.goalDisk = current
        let after = current?.reading
        if let followUpID, cleanupSession?.id == followUpID {
            cleanupSession?.measure(after)
        } else {
            cleanupSession = CleanupSession(results: results, goal: goal, before: before, after: after)
        }
        maintenance.invalidateTrashReminder()
        lastRun = runningTasks ? CareOutcome(results, planned: results.count + skipped, before: before,
                                            after: after, outstanding: outstanding, goal: goal) : nil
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
        showingRecovery = false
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
    let volume: UUID?
    let reading: StorageTrend.Point?

    init?() {
        guard let values = try? FileManager.default.homeDirectoryForCurrentUser.resourceValues(
            forKeys: [.volumeTotalCapacityKey, .volumeAvailableCapacityKey, .volumeUUIDStringKey]),
              let total = values.volumeTotalCapacity, total > 0, let free = values.volumeAvailableCapacity else { return nil }
        self.total = Int64(total)
        volume = values.volumeUUIDString.flatMap(UUID.init(uuidString:))
        available = Int64(max(0, min(free, total)))
        reading = StorageTrend.Point(available: available, total: self.total)
    }
}

@MainActor @Observable
final class Metrics {
    private var source = MacVitals()
    let devices = DeviceMonitor()
    let health = HealthMonitor()
    let trends = StorageTrends()
    var disk = Disk()
    var updated = Date()
    var samples: [MacSample] = []
    var latest: MacSample? { samples.last }

    func refresh() {
        disk = Disk()
        trends.observe(available: disk?.available, total: disk?.total, volume: disk?.volume, reserve: health.reserve,
                       processes: health.processes)
        updated = Date()
    }

    @ObservationIgnored private var sampler: Task<Void, Never>?

    func start() {
        guard sampler == nil else { return }
        devices.start(health: health)
        refresh()
        sampler = Task { await run() }
    }

    private func run() async {
        while !Task.isCancelled {
            samples.append(source.sample())
            if samples.count > 300 { samples.removeFirst() }
            if Date().timeIntervalSince(updated) >= (trends.adaptive ? 10 : 20) { refresh() }
            if let latest {
                health.check(latest, freeBytes: disk?.available, diskUpdated: updated, volume: disk?.volume, trends: trends)
            }
            try? await Task.sleep(for: .seconds(2))
        }
    }
}
