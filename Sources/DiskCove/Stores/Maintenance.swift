import SwiftUI
import CoveCore

@MainActor @Observable
final class Maintenance {
    private let defaults: UserDefaults
    @ObservationIgnored private var timer: Task<Void, Never>?
    @ObservationIgnored private var scan: Task<Void, Never>?
    private(set) var running = false
    private(set) var pending: CareReport?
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
    var malware: Bool { didSet { defaults.set(malware, forKey: "careMalware") } }
    private(set) var checkingMalware = false
    private(set) var malwareProblem: String?
    private var malwareRetry: Date?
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
        }
    }
    var nextMalware: Date? { malwareSchedule.next(after: malwareAnchor).map { max($0, malwareRetry ?? .distantPast) } }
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
    var mail: Bool { didSet { defaults.set(mail, forKey: "careMail") } }
    var updates: Bool { didSet { defaults.set(updates, forKey: "careUpdates") } }
    var signatures: Bool { didSet { defaults.set(!signatures, forKey: "skipSignatures") } }
    var nextScan: Date? { schedule.next(after: scanAnchor).map { max($0, retryAfter ?? .distantPast) } }
    var nextReminder: Date? { reminders.next(after: reminderAnchor) }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        malware = defaults.bool(forKey: "careMalware")
        malwareAnchor = defaults.object(forKey: "malwareAnchor") as? Date ?? .now
        downloadsAnchor = defaults.object(forKey: "downloadsAnchor") as? Date ?? .now
        malwareSchedule = Cadence(rawValue: defaults.string(forKey: "malwareCadence") ?? "") ?? .off
        watchDownloads = defaults.bool(forKey: "malwareDownloads")
        mail = defaults.bool(forKey: "careMail")
        updates = defaults.bool(forKey: "careUpdates")
        ignoredUpdates = Set(defaults.stringArray(forKey: "ignoredUpdates") ?? [])
        updateSchedule = Cadence(rawValue: defaults.string(forKey: "versionCadence") ?? "") ?? .off
        versionAnchor = defaults.object(forKey: "versionAnchor") as? Date ?? .now
        signatures = !defaults.bool(forKey: "skipSignatures")
        schedule = Cadence(rawValue: defaults.string(forKey: "backgroundCadence") ?? "") ?? .off
        reminders = Cadence(rawValue: defaults.string(forKey: "reminderCadence") ?? "") ?? .off
        scanAnchor = defaults.object(forKey: "backgroundAnchor") as? Date
        reminderAnchor = defaults.object(forKey: "reminderAnchor") as? Date
        lastScan = defaults.object(forKey: "lastSmartScan") as? Date
    }

    func options(background: Bool) -> CareOptions {
        CareOptions(includeMail: !background && mail, includeUpdates: !background && updates, includeIntegrity: signatures,
                    includeMalware: !background && malware)
    }

    func start(workspace: Workspace, metrics: Metrics) {
        guard timer == nil else { return }
        timer = Task { [weak self, weak workspace, weak metrics] in
            while !Task.isCancelled {
                guard let self, let workspace, let metrics else { return }
                if !workspace.locked {
                    if schedule.due(since: scanAnchor, now: .now, retryAfter: retryAfter) && scan == nil {
                        run(workspace: workspace, metrics: metrics)
                    } else if updateSchedule.due(since: versionAnchor, now: .now, retryAfter: versionRetry) && scan == nil {
                        checkVersions(workspace: workspace, metrics: metrics)
                    } else if scan == nil, Date() >= (malwareRetry ?? .distantPast) {
                        if malwareSchedule.due(since: malwareAnchor, now: .now) {
                            checkMalware(.quick, workspace: workspace, metrics: metrics)
                        } else if watchDownloads {
                            checkMalware(.downloads(since: downloadsAnchor), workspace: workspace, metrics: metrics)
                        }
                    }
                    reminderDue = reminders.due(since: reminderAnchor, now: .now)
                    if reminderDue, let nextReminder {
                        metrics.health.notify("maintenance", title: "Time for a Mac checkup",
                            body: "Open DiskCove Assistant to review your recommendations.", since: nextReminder)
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
                completed(report, background: true)
                metrics.trends.measureFolders()
                metrics.health.notify("background", title: "DiskCove scan finished",
                    body: "Review your results in Assistant. No files were changed.", since: report.date)
            case .failure(let error):
                problem = error.localizedDescription
                retryAfter = .now + 3600
            }
        }
    }

    func completed(_ report: CareReport, background: Bool) {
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
                versionProblem = "Scheduled check failed. DiskCove will retry in an hour."
                versionRetry = .now + 3600
                return
            }
            checkedVersions(report)
            // Never replace a reviewed Homebrew selection with a catalog-only result.
            if workspace.updates == nil { workspace.updates = report }
            else { pendingVersions = report }
            if report.excluding(ignoredUpdates).rows.contains(where: \.available) {
                metrics.health.notify("versions", title: "App updates available to review",
                    body: "Open App Updates in DiskCove. Nothing was installed.", since: report.date)
            }
        }
    }

    func resetMalwareCheck() {
        if checkingMalware { interrupt() }
        malwareProblem = nil
        malwareRetry = nil
    }

    private func checkMalware(_ scope: MalwareScope, workspace: Workspace, metrics: Metrics) {
        checkingMalware = true
        let started = Date()
        let ignored = workspace.ignored
        let job = Task.detached(priority: .utility) { [engine = workspace.malware] in
            try engine.scan(scope, ignoring: ignored)
        }
        scan = Task {
            let result = await withTaskCancellationHandler { await job.result } onCancel: { job.cancel() }
            guard !Task.isCancelled else { return }
            checkingMalware = false
            scan = nil
            guard ignored == workspace.ignored else { return }
            switch result {
            case .success(let report):
                malwareProblem = nil
                malwareRetry = nil
                if case .quick = scope { malwareAnchor = started }
                if !report.truncated { downloadsAnchor = started }
                if case .downloads = scope, report.checked == 0, !report.partial { return }
                workspace.acceptMalware(report)
                if !report.findings.isEmpty {
                    metrics.health.notify("malware", title: "ClamAV flagged files",
                        body: "Review Malware Scan in DiskCove. No files were moved.", since: started)
                }
            case .failure(let error):
                malwareProblem = error.localizedDescription
                malwareRetry = .now + 3600
                metrics.health.notify("malwareUnavailable", title: "Malware scan unavailable",
                    body: "Open Malware Scan to check the engine and signatures.", since: started)
            }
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
        guard let pending, !workspace.locked, workspace.picks[.overview]?.isEmpty != false else { return }
        self.pending = nil
        workspace.accept(pending)
        workspace.showResults(.overview)
        dismissReminder()
    }
}
