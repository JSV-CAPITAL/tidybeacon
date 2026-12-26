import AppKit

public struct CareOptions: Sendable, Equatable {
    public var includeMail: Bool
    public var includeUpdates: Bool
    public var includeIntegrity: Bool

    public init(includeMail: Bool = false, includeUpdates: Bool = false, includeIntegrity: Bool = true) {
        self.includeMail = includeMail
        self.includeUpdates = includeUpdates
        self.includeIntegrity = includeIntegrity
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
    case integrity = "App signatures"
    case startup = "Startup checks"
    case running = "Running apps"
    case agents = "Enabled helpers"
    case updates = "App updates"
    case unused = "Inactive apps"
    case leftovers = "Leftovers"
    case files = "Large or old downloads"
    case duplicates = "Duplicate downloads"
    case developer = "Xcode build data"

    public var category: CareCategory {
        switch self {
        case .cleanup, .browser, .mail: .cleanup
        case .integrity, .startup: .protection
        case .running, .agents: .performance
        case .updates, .unused, .leftovers: .applications
        case .files, .duplicates, .developer: .storage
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
    public let startup: StartupReport?
    public let startupFlags: [StartupItem]
    public let heavyApps: [CareApp]
    public let updates: UpdateCheck?
    public let unusedApps: [InstalledApp]
    public let leftovers: [ToolItem]
    public let checks: [CareCheck]
    public let date: Date

    public var isPartial: Bool { checks.contains { $0.status == .partial || $0.status == .unavailable } }
}

public struct CareApp: Identifiable, Sendable {
    public let id: pid_t
    public let name: String
    public let residentBytes: Int64
    public let cpu: Double?

    static func review(name: String, previous: AppUsage?, current: AppUsage) -> Self? {
        let cpu = current.cpu(since: previous)
        guard current.residentBytes >= 1_073_741_824 || (cpu ?? 0) >= 0.8 else { return nil }
        return Self(id: current.pid, name: name, residentBytes: current.residentBytes, cpu: cpu)
    }

    @MainActor public static func visible() -> [pid_t: String] {
        var apps = [pid_t: String]()
        for app in NSWorkspace.shared.runningApplications where app.activationPolicy == .regular &&
            !app.isTerminated && app.processIdentifier > 1 && app.processIdentifier != getpid() {
            apps[app.processIdentifier] = app.localizedName ?? "App \(app.processIdentifier)"
        }
        return apps
    }

    static func sample(_ visibleApps: @MainActor @Sendable () -> [pid_t: String]) async throws
        -> (apps: [CareApp], skipped: Int) {
        let start = await visibleApps()
        guard !start.isEmpty else { return ([], 0) }
        var first = [pid_t: AppUsage]()
        for pid in start.keys { first[pid] = AppUsage.read(pid: pid) }
        try await Task.sleep(for: .seconds(1))
        var heavy = [CareApp]()
        var skipped = 0
        for (pid, name) in await visibleApps() {
            try Task.checkCancellation()
            guard let current = AppUsage.read(pid: pid) else { skipped += 1; continue }
            if first[pid]?.sameProcess(as: current) != true { skipped += 1 }
            if let row = review(name: name, previous: first[pid], current: current) { heavy.append(row) }
        }
        return (heavy.sorted { $0.residentBytes > $1.residentBytes }, skipped)
    }
}

public extension Scanner {
    func careScan(options: CareOptions = .init(), applications: Applications = Applications(),
                  browsers: BrowserStorage = BrowserStorage(), mail: MailDownloads = MailDownloads(),
                  integrity: AppIntegrity = AppIntegrity(), startup: StartupItems = StartupItems(),
                  leftovers: Leftovers = Leftovers(), catalog: AppCatalog = AppCatalog(), brew: BrewUpdates? = nil,
                  isRunning: @Sendable (String) -> Bool, isKnown: @Sendable (String) -> Bool,
                  visibleApps: @MainActor @Sendable () -> [pid_t: String] = { CareApp.visible() },
                  progress: @Sendable (String, Int) -> Void = { _, _ in }) async throws -> CareReport {
        func begin(_ tool: CareTool) throws {
            try Task.checkCancellation()
            progress(tool.rawValue, -1)
            try Task.checkCancellation()
        }

        let smart = try smartScan(progress: progress)
        // Failures in an optional inventory must not discard successful reviews.
        try begin(.browser)
        let browserReport = try? browsers.scan(ignoring: ignored, isRunning: isRunning)
        var mailReport: MailDownloadReport?
        if options.includeMail {
            try begin(.mail)
            mailReport = try? mail.scan(ignoring: ignored, isRunning: isRunning)
        }
        var signatures: IntegrityReport?
        if options.includeIntegrity {
            try begin(.integrity)
            signatures = try? integrity.scan(applications) { _, count in progress(CareTool.integrity.rawValue, count) }
        }
        try begin(.startup)
        let helpers = try? startup.scan()
        let flags = helpers?.items.filter { $0.enabled == true && $0.needsReview } ?? []
        try begin(.running)
        let samples = try await CareApp.sample(visibleApps)
        var updates: UpdateCheck?
        if options.includeUpdates {
            try begin(.updates)
            updates = try? await UpdateCheck.run(apps: applications, catalog: catalog, brew: brew) { _, count in
                progress(CareTool.updates.rawValue, count)
            }
        }
        try begin(.unused)
        let triage = try? applications.triage(measure: false, ignoring: ignored)
        let unused = triage?.matching("", order: .oldest, inactiveOnly: true, running: [])
            .filter { !isRunning($0.bundleID) } ?? []
        try begin(.leftovers)
        let remnants = try? leftovers.scan(ignoring: ignored, isKnown: isKnown)
        try Task.checkCancellation()
        let checks: [CareCheck] = [
            .cleanup(smart.cleanup), .browser(browserReport), .mail(mailReport, enabled: options.includeMail),
            .integrity(signatures, enabled: options.includeIntegrity), .startup(helpers, flagged: flags.count),
            .running(samples.apps, skipped: samples.skipped), .agents(helpers),
            .updates(updates, enabled: options.includeUpdates), .unused(triage, count: unused.count),
            .leftovers(remnants), .files(smart), .duplicates(smart.duplicates), .developer(smart)
        ]
        try Task.checkCancellation()
        let cleanup = try SmartCleanup(smart: smart, browsers: browserReport?.items ?? [], mail: mailReport?.items ?? [])
        return CareReport(smart: smart, cleanup: cleanup, options: options, browsers: browserReport, mail: mailReport, integrity: signatures,
                          startup: helpers, startupFlags: flags, heavyApps: samples.apps, updates: updates,
                          unusedApps: unused, leftovers: remnants?.items ?? [], checks: checks, date: .now)
    }
}
