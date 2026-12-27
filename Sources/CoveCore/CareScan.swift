import AppKit

public struct CareOptions: Sendable, Equatable {
    public var includeMail: Bool
    public var includeUpdates: Bool
    public var includeIntegrity: Bool
    public var includeMalware: Bool
    public var fileFolders: [URL]?
    public var includeSimilar: Bool
    public var includeAdvanced = false
    public var includeTrash = false
    public var includeStore = false
    public var includePublishers = false
    public var ignoredUpdates: Set<String> = []

    public init(includeMail: Bool = false, includeUpdates: Bool = false, includeIntegrity: Bool = true,
                includeMalware: Bool = false, fileFolders: [URL]? = nil, includeSimilar: Bool = false) {
        self.includeMail = includeMail
        self.includeUpdates = includeUpdates
        self.includeIntegrity = includeIntegrity
        self.includeMalware = includeMalware
        self.fileFolders = fileFolders
        self.includeSimilar = includeSimilar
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
    public let heavyApps: [CareApp]
    public let updates: UpdateCheck?
    public let unusedApps: [InstalledApp]
    public let leftovers: [ToolItem]
    public let checks: [CareCheck]
    public let date: Date
    let advanced: AdvancedStorage.Report?
    let ignored: IgnoreList
    let usedBrew: Bool

    public var isPartial: Bool { checks.contains { $0.status == .partial || $0.status == .unavailable } }
}

public struct CareApp: Identifiable, Sendable {
    public let id: pid_t
    public let name: String
    public let residentBytes: Int64
    public let cpu: Double?

    static func review(_ app: ProcessLoad) -> Self? {
        guard let memory = app.residentBytes, memory >= 1_073_741_824 || (app.cpu ?? 0) >= 0.8 else { return nil }
        return Self(id: app.id, name: app.name, residentBytes: memory, cpu: app.cpu)
    }

    static func sample(_ visibleApps: @MainActor @Sendable () -> ProcessReport.Applications) async throws
        -> (apps: [CareApp], skipped: Int, incomplete: Bool) {
        let start = await visibleApps()
        guard !start.isEmpty else { return ([], 0, false) }
        let first = ProcessReport.read(apps: start, previous: nil)
        try await Task.sleep(for: .seconds(1))
        let visible = await visibleApps()
        try Task.checkCancellation()
        let report = ProcessReport.read(apps: visible, previous: first)
        let skipped = visible.count - report.apps.filter { $0.cpu != nil && $0.residentBytes != nil }.count
        let heavy = report.apps.compactMap(review).sorted { $0.residentBytes > $1.residentBytes }
        return (heavy, skipped, first.incomplete || report.incomplete)
    }
}

public extension Scanner {
    func careScan(options: CareOptions = .init(), retry: (report: CareReport, tool: CareTool)? = nil,
                  applications: Applications = Applications(),
                  browsers: BrowserStorage = BrowserStorage(), mail: MailDownloads = MailDownloads(),
                  integrity: AppIntegrity = AppIntegrity(), startup: StartupItems = StartupItems(),
                  leftovers: Leftovers = Leftovers(), catalog: AppCatalog = AppCatalog(), brew: BrewUpdates? = nil,
                  malware: MalwareScanner? = nil,
                  trash: TrashInventory? = nil, history: ActivityHistory? = nil, advancedStorage: AdvancedStorage? = nil,
                  isRunning: @Sendable (String) -> Bool, isKnown: @Sendable (String) -> Bool,
                  visibleApps: @MainActor @Sendable () -> ProcessReport.Applications = { ProcessReport.visibleApps(excluding: getpid()) },
                  progress: @Sendable (String, Int) -> Void = { _, _ in }) async throws -> CareReport {
        try Task.checkCancellation()
        if let retry {
            try retry.report.validateRetry(retry.tool, options: options, home: home, ignored: ignored, usedBrew: brew != nil)
        }
        let previous = retry?.report
        let tools = retry?.tool.retryGroup ?? Set(CareTool.allCases)
        var checks = Dictionary(uniqueKeysWithValues: (previous?.checks ?? []).map { ($0.id, $0) })
        func record(_ check: CareCheck) {
            checks[check.id] = check
            if previous != nil && check.status != .off { checks[check.id]?.checkedAt = .now }
        }

        func begin(_ tool: CareTool) throws {
            try Task.checkCancellation()
            progress(tool.rawValue, -1)
            try Task.checkCancellation()
        }

        let smart = try smartScan(fileFolders: options.fileFolders, includeSimilar: options.includeSimilar,
                                  previous: previous?.smart, tools: tools, progress: progress)
        if tools.contains(.cleanup) { record(.cleanup(smart.cleanup)) }
        if tools.contains(.files) {
            record(.files(smart))
            record(.duplicates(smart))
            record(.similar(smart, enabled: options.includeSimilar))
        }
        if tools.contains(.developer) { record(.developer(smart)) }

        // Failures in an optional inventory must not discard successful reviews.
        var browserReport = previous?.browsers
        if tools.contains(.browser) {
            try begin(.browser)
            browserReport = try? browsers.scan(ignoring: ignored, isRunning: isRunning)
            record(.browser(browserReport))
        }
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
                    includeDownloads: smart.downloads != nil, isRunning: isRunning)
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
        var signatures = previous?.integrity
        if tools.contains(.integrity) {
            if options.includeIntegrity {
                try begin(.integrity)
                signatures = try? integrity.scan(applications) { _, count in progress(CareTool.integrity.rawValue, count) }
            }
            record(.integrity(signatures, enabled: options.includeIntegrity))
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
                    try Task.checkCancellation()
                    threats = nil
                    record(CareCheck(.malware, .unavailable, error.localizedDescription))
                }
            } else {
                record(CareCheck(.malware, .off, "Optional local Quick Scan"))
            }
        }
        var helpers = previous?.startup
        var flags = previous?.startupFlags ?? []
        if tools.contains(.startup) {
            try begin(.startup)
            helpers = try? startup.scan()
            flags = helpers?.items.filter { $0.enabled == true && $0.needsReview } ?? []
            record(.startup(helpers, flagged: flags.count))
            record(.agents(helpers))
        }
        var heavyApps = previous?.heavyApps ?? []
        if tools.contains(.running) {
            try begin(.running)
            let samples = try await CareApp.sample(visibleApps)
            heavyApps = samples.apps
            record(.running(heavyApps, skipped: samples.skipped, incomplete: samples.incomplete))
        }
        var updates = previous?.updates
        if tools.contains(.updates) {
            if options.includeUpdates {
                try begin(.updates)
                updates = try? await UpdateCheck.run(apps: applications, catalog: catalog, brew: brew,
                    includeStore: options.includeStore, includePublishers: options.includePublishers,
                    excluding: options.ignoredUpdates) { _, count in
                    progress(CareTool.updates.rawValue, count)
                }
            }
            record(.updates(updates, enabled: options.includeUpdates))
        }
        var unused = previous?.unusedApps ?? []
        if tools.contains(.unused) {
            try begin(.unused)
            let triage = try? applications.triage(measure: false, ignoring: ignored)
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
        try Task.checkCancellation()
        let cleanup: SmartCleanup
        if let previous, tools.isDisjoint(with: [.cleanup, .files, .developer, .browser, .mail, .advanced]) {
            cleanup = previous.cleanup
        } else {
            cleanup = try SmartCleanup(smart: smart, browsers: browserReport?.items ?? [], mail: mailReport?.items ?? [],
                                       advanced: advanced?.entries ?? [])
        }
        try Task.checkCancellation()
        return CareReport(smart: smart, cleanup: cleanup, options: options, browsers: browserReport, mail: mailReport, integrity: signatures,
                          malware: threats, startup: helpers, startupFlags: flags, heavyApps: heavyApps, updates: updates,
                          unusedApps: unused, leftovers: remnants, checks: CareTool.allCases.compactMap { checks[$0] },
                          date: previous?.date ?? .now, advanced: advanced, ignored: ignored, usedBrew: previous?.usedBrew ?? (brew != nil))
    }
}
