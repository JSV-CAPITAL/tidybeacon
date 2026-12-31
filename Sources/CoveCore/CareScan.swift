import AppKit

public struct CareOptions: Sendable, Equatable {
    public private(set) var isQuick = false
    public static let quick: Self = {
        var options = Self(includeIntegrity: false, fileFolders: [])
        options.isQuick = true
        return options
    }()

    public var includeMail: Bool
    public var includeUpdates: Bool
    public var includeIntegrity: Bool
    public var includeMalware: Bool
    public var fileFolders: [URL]?
    public var includeSimilar: Bool
    public var copySelection: CopySelection
    public var includeAdvanced = false
    public var includeTrash = false
    public var includeStore = false
    public var includePublishers = false
    public var ignoredUpdates: Set<String> = []

    /// Standard checks start on. Optional checks still require their individual opt-ins.
    public var excluded = Set<CareTool>()
    public static let standard: Set<CareTool> = [.cleanup, .browser, .startup, .agents, .running,
                                                .unused, .leftovers, .developer, .files, .duplicates]

    public var enabledChecks: Set<CareTool> {
        var checks: Set<CareTool> = [.cleanup, .browser, .startup, .agents, .running]
        if isQuick { return checks.subtracting(excluded) }
        checks.formUnion([.unused, .leftovers, .developer])
        if includeMail { checks.insert(.mail) }
        if includeAdvanced { checks.insert(.advanced) }
        if includeTrash { checks.insert(.trash) }
        if includeIntegrity { checks.insert(.integrity) }
        if includeMalware { checks.insert(.malware) }
        if includeUpdates { checks.insert(.updates) }
        if fileFolders?.isEmpty != true {
            checks.formUnion([.files, .duplicates])
            if includeSimilar { checks.insert(.similar) }
        }
        return checks.subtracting(excluded)
    }

    public init(includeMail: Bool = false, includeUpdates: Bool = false, includeIntegrity: Bool = true,
                includeMalware: Bool = false, fileFolders: [URL]? = nil, includeSimilar: Bool = false,
                copySelection: CopySelection = .oldest) {
        self.includeMail = includeMail
        self.includeUpdates = includeUpdates
        self.includeIntegrity = includeIntegrity
        self.includeMalware = includeMalware
        self.fileFolders = fileFolders
        self.includeSimilar = includeSimilar
        self.copySelection = copySelection
    }
}

public enum CareCategory: String, CaseIterable, Identifiable, Sendable {
    case cleanup = "Cleanup"
    case protection = "Protection"
    case performance = "Performance"
    case applications = "Applications"
    case storage = "Storage"

    public var id: Self { self }
}

public enum CareTool: String, CaseIterable, Sendable {
    case cleanup = "Quick Cleanup"
    case browser = "Browser caches"
    case mail = "Mail downloads"
    case advanced = "Advanced Cleanup"
    case trash = "Trash Review"
    case integrity = "App signatures"
    case malware = "Malware Scan"
    case startup = "Startup checks"
    case running = "Running apps"
    case agents = "Enabled helpers"
    case updates = "App updates"
    case unused = "Inactive apps"
    case leftovers = "Leftovers"
    case files = "Large or old files"
    case duplicates = "Duplicate files"
    case similar = "Similar images"
    case developer = "Xcode build data"

    static let folderChecks: Set<Self> = [.files, .duplicates, .similar]

    public var category: CareCategory {
        switch self {
        case .cleanup, .browser, .mail, .advanced, .trash: .cleanup
        case .integrity, .malware, .startup: .protection
        case .running, .agents: .performance
        case .updates, .unused, .leftovers: .applications
        case .files, .duplicates, .similar, .developer: .storage
        }
    }
}

public enum CareStatus: Sendable { case complete, partial, unavailable, off }

public struct CareCheck: Identifiable, Sendable {
    public let id: CareTool
    public var title: String { id.rawValue }
    public var category: CareCategory { id.category }
    public let status: CareStatus
    public let count: Int
    public let bytes: Int64?
    public let detail: String
    /// Nil until this check has been refreshed since the full scan.
    public internal(set) var checkedAt: Date?

    init(_ id: CareTool, _ status: CareStatus, _ detail: String, count: Int = 0, bytes: Int64? = nil) {
        self.id = id
        self.status = status
        self.detail = detail
        self.count = count
        self.bytes = bytes
    }
}

public struct CareReport: Sendable {
    public let smart: SmartReport
    public let cleanup: SmartCleanup
    public let options: CareOptions
    public let browsers: BrowserReport?
    public let mail: MailDownloadReport?
    public let integrity: IntegrityReport?
    public let malware: MalwareReport?
    public let startup: StartupReport?
    public let startupFlags: [StartupItem]
    public let performance: CarePerformance
    public var heavyApps: [CareApp] { performance.observations.filter(\.needsReview) }
    public let updates: UpdateCheck?
    public let unusedApps: [InstalledApp]
    public internal(set) var usageInventory: AppInventoryCoverage?
    public let leftovers: [ToolItem]
    public let checks: [CareCheck]
    public let date: Date
    public let advanced: AdvancedStorage.Report?
    let ignored: IgnoreList
    let usedBrew: Bool

    public var isPartial: Bool { checks.contains { $0.status == .partial || $0.status == .unavailable } }
}

public extension Scanner {
    func careScan(options: CareOptions = .init(), retry: (report: CareReport, tool: CareTool)? = nil,
                  applications: Applications = Applications(),
                  browsers: BrowserStorage = BrowserStorage(), mail: MailDownloads = MailDownloads(),
                  integrity: AppIntegrity = AppIntegrity(), startup: StartupItems = StartupItems(),
                  leftovers: Leftovers = Leftovers(), catalog: AppCatalog = AppCatalog(), brew: BrewUpdates? = nil,
                  malware: MalwareScanner? = nil,
                  trash: TrashInventory? = nil, history: ActivityHistory? = nil, advancedStorage: AdvancedStorage? = nil,
                  xcodeIsBusy: @Sendable () -> Bool = XcodeStorage.isBusy,
                  isRunning: @Sendable (String) -> Bool, isKnown: @Sendable (String) -> Bool,
                  processContext: @MainActor @Sendable () -> CarePerformance.Context = { .init() },
                  visibleApps: @MainActor @Sendable () -> ProcessReport.Applications = { ProcessReport.visibleApps(excluding: getpid()) },
                  progress: @Sendable (String, Int) -> Void = { _, _ in }) async throws -> CareReport {
        try CarePacing.checkpoint()
        if let retry {
            try retry.report.validateRetry(retry.tool, options: options, home: home, ignored: ignored, usedBrew: brew != nil)
        }
        let previous = retry?.report
        let enabled = options.enabledChecks
        guard !enabled.isEmpty else { throw CareRetryError.empty }
        let tools = retry.map { $0.tool.retryGroup.intersection(enabled) } ?? enabled
        var checks = Dictionary(uniqueKeysWithValues: (previous?.checks ?? []).map { ($0.id, $0) })
        if previous == nil && !options.isQuick {
            for tool in CareTool.allCases where !enabled.contains(tool) {
                let noFolders = CareTool.folderChecks.contains(tool) && options.fileFolders?.isEmpty == true
                checks[tool] = CareCheck(tool, .off, noFolders ? "No personal folders selected." : "Off in Scan Options.")
            }
        }
        func record(_ check: CareCheck) {
            checks[check.id] = check
            if check.status != .off, !Task.isCancelled { onPreview?(.check(check)) }
            if previous != nil && check.status != .off { checks[check.id]?.checkedAt = .now }
        }

        func begin(_ tool: CareTool) throws {
            try CarePacing.checkpoint()
            progress(tool.rawValue, -1)
            try CarePacing.checkpoint()
        }

        let reviewing = previous == nil && !options.isQuick && onPreview != nil
        var browserReport = previous?.browsers
        func checkBrowsers() throws {
            try begin(.browser)
            browserReport = try? browsers.scan(ignoring: ignored, isRunning: isRunning)
            record(.browser(browserReport))
            if reviewing, let browserReport {
                preview(.browser, browserReport.items.compactMap { SmartCleanup.Entry.tool($0) })
            }
            try CarePacing.checkpoint()
        }

        // Finish independent reviews before comparing personal files. Quick never enters personal folders.
        if reviewing, tools.contains(.browser), !tools.contains(.cleanup) { try checkBrowsers() }
        // Overlap the one-second process sample with independent disk work. It is
        // a dated snapshot, never a live authority for taking process actions.
        let overlap = CarePacing.current?.allowOverlap ?? true
        async let running: CarePerformance? = overlap && tools.contains(.running)
            ? CarePerformance.sample(visibleApps, context: processContext) : nil
        let smart = try smartScan(fileFolders: options.isQuick ? [] : options.fileFolders, includeSimilar: options.includeSimilar,
                                  copySelection: options.copySelection, previous: previous?.smart, tools: tools,
                                  previewCleanup: reviewing, completed: { check in
            record(check)
            if reviewing, tools.contains(.browser), check.id == .cleanup { try checkBrowsers() }
        }, progress: progress)
        if tools.contains(.files), smart.files == nil { record(.noFolders(.files, smart)) }
        if tools.contains(.duplicates), smart.duplicates == nil { record(.noFolders(.duplicates, smart)) }
        if tools.contains(.similar) { record(.similar(smart, enabled: true)) }
        if reviewing, tools.contains(.developer), !smart.xcode.isEmpty, !xcodeIsBusy() {
            preview(.xcode, smart.xcode.compactMap { SmartCleanup.Entry.tool($0) })
            try CarePacing.checkpoint()
        }

        // Failures in an optional inventory must not discard successful reviews.
        if !reviewing, tools.contains(.browser) { try checkBrowsers() }
        var mailReport = previous?.mail
        if tools.contains(.mail) {
            if options.includeMail {
                try begin(.mail)
                mailReport = try? mail.scan(ignoring: ignored, isRunning: isRunning)
            }
            record(.mail(mailReport, enabled: options.includeMail))
        }
        var advanced = previous?.advanced
        if tools.contains(.advanced) {
            if options.includeAdvanced {
                try begin(.advanced)
                advanced = try? (advancedStorage ?? AdvancedStorage(home: home)).scan(ignoring: ignored, includeManaged: false,
                    includeDownloads: smart.downloads != nil, records: history?.records ?? [], isRunning: isRunning)
            }
            record(.advanced(advanced, enabled: options.includeAdvanced))
        }
        if tools.contains(.trash) {
            var trashReport: TrashReport?
            if options.includeTrash {
                try begin(.trash)
                trashReport = try? (trash ?? TrashInventory(home: home, mounts: [])).scan(ignoring: ignored, history: history)
            }
            record(.trash(trashReport, enabled: options.includeTrash))
        }
        // Read once per scan or targeted retry. A local retry never repeats online update checks.
        var snapshot: AppInventory?
        func applicationInventory() throws -> AppInventory {
            if let snapshot { return snapshot }
            let current = try applications.inventory(ignoring: ignored)
            snapshot = current
            return current
        }
        var signatures = previous?.integrity
        if tools.contains(.integrity) {
            if options.includeIntegrity {
                try begin(.integrity)
                signatures = try? integrity.scan(applications, inventory: applicationInventory()) { _, count in
                    progress(CareTool.integrity.rawValue, count)
                }
            }
        }
        var threats = previous?.malware
        if tools.contains(.malware) {
            if options.includeMalware {
                try begin(.malware)
                do {
                    let report = try (malware ?? MalwareScanner(home: home)).scan(.quick, ignoring: ignored, progress: progress)
                    threats = report
                    record(CareCheck(.malware, report.partial ? .partial : .complete, report.summary,
                                     count: report.findings.count))
                } catch {
                    try CarePacing.checkpoint()
                    threats = nil
                    record(CareCheck(.malware, .unavailable, error.localizedDescription))
                }
            } else {
                record(CareCheck(.malware, .off, "Optional local Quick Scan"))
            }
        }
        var helpers = previous?.startup
        var flags = previous?.startupFlags ?? []
        if !tools.isDisjoint(with: [.startup, .agents]) {
            try begin(tools.contains(.startup) ? .startup : .agents)
            helpers = try? startup.scan()
            if tools.contains(.startup) {
                flags = helpers?.items.filter { $0.enabled == true && $0.needsReview } ?? []
                record(.startup(helpers, flagged: flags.count))
            }
            if tools.contains(.agents) { record(.agents(helpers)) }
        }
        var performance = previous?.performance ?? CarePerformance()
        if tools.contains(.running) {
            try begin(.running)
            if overlap {
                if let sample = try await running { performance = sample }
            } else {
                performance = try await CarePerformance.sample(visibleApps, context: processContext)
            }
            record(.running(performance))
        }
        var updates = previous?.updates
        if tools.contains(.updates) {
            if options.includeUpdates {
                try begin(.updates)
                updates = try? await UpdateCheck.run(apps: applications, inventory: applicationInventory(), catalog: catalog, brew: brew,
                    includeStore: options.includeStore, includePublishers: options.includePublishers,
                    excluding: options.ignoredUpdates) { _, count in
                    progress(CareTool.updates.rawValue, count)
                }
            }
            record(.updates(updates, enabled: options.includeUpdates))
        }
        var unused = previous?.unusedApps ?? []
        var usageInventory = previous?.usageInventory
        if tools.contains(.unused) {
            try begin(.unused)
            let triage = try? applications.usage(in: applicationInventory(), ignoring: ignored)
            usageInventory = triage?.inventory
            unused = triage?.matching("", order: .oldest, inactiveOnly: true, running: [])
                .filter { !isRunning($0.bundleID) } ?? []
            record(.unused(triage, count: unused.count))
        }
        var remnants = previous?.leftovers ?? []
        if tools.contains(.leftovers) {
            try begin(.leftovers)
            let report = try? leftovers.scan(ignoring: ignored, isKnown: isKnown)
            remnants = report?.items ?? []
            record(.leftovers(report))
        }
        try CarePacing.checkpoint()
        let cleanup: SmartCleanup
        if let previous, tools.isDisjoint(with: [.cleanup, .files, .duplicates, .similar, .developer, .browser, .mail, .advanced]) {
            cleanup = previous.cleanup
        } else {
            let xcodeBusy = !smart.xcode.isEmpty && (tools.contains(.developer) ? xcodeIsBusy() : checks[.developer]?.status == .unavailable)
            if tools.contains(.developer) {
                record(xcodeBusy ? CareCheck(.developer, .unavailable, "Quit Xcode and finish builds, then retry to include build data.")
                                  : .developer(smart))
            }
            cleanup = try SmartCleanup(smart: smart, browsers: browserReport?.items ?? [], mail: mailReport?.items ?? [],
                                       advanced: advanced?.entries ?? [], observations: advanced?.observations ?? [], xcodeBusy: xcodeBusy)
        }
        try CarePacing.checkpoint()
        if tools.contains(.integrity) {
            signatures = try signatures?.revalidated(in: applications)
            record(.integrity(signatures, enabled: options.includeIntegrity))
        }
        try CarePacing.checkpoint()
        return CareReport(smart: smart, cleanup: cleanup, options: options, browsers: browserReport, mail: mailReport, integrity: signatures,
                          malware: threats, startup: helpers, startupFlags: flags, performance: performance, updates: updates,
                          unusedApps: unused, usageInventory: usageInventory, leftovers: remnants, checks: CareTool.allCases.compactMap { checks[$0] },
                          date: previous?.date ?? .now, advanced: advanced, ignored: ignored, usedBrew: previous?.usedBrew ?? (brew != nil))
    }
}
