import CoveCore
import SwiftUI
import ApplicationServices
import UserNotifications

@MainActor @Observable
final class HealthMonitor {
    private let defaults: UserDefaults
    @ObservationIgnored private var helper: BackgroundProtection?
    private(set) var inbox: AlertInbox? {
        didSet { if inbox == nil { inboxIncidents.removeAll() } }
    }
    @ObservationIgnored private(set) var inboxIncidents = [AlertInbox.Kind: UUID]()
    private(set) var inboxProblem: String?

    func loadInbox(_ helper: BackgroundProtection) {
        self.helper = helper
        do {
            try helper.prepareForApp()
            inbox = try helper.inbox()
            inboxProblem = nil
        } catch BackgroundProtection.ProtocolError.incompatible {
            inbox = nil
            inboxProblem = "This version can’t read the helper’s records. Open a matching, up-to-date copy of TidyBeacon. Saved alerts are untouched."
        } catch {
            inbox = nil
            inboxProblem = "Couldn’t read Alert Inbox. Check Application Support access and try again."
        }
    }

    func saveInbox(_ next: AlertInbox?) {
        guard let helper, inbox != next else { return }
        do {
            try helper.saveInbox(next, replacing: inbox)
            inbox = next
            inboxProblem = nil
        } catch {
            loadInbox(helper)
            inboxProblem = "Couldn’t save this change. Refresh the inbox and try again."
        }
    }

    private func due(_ issue: HealthSignal) -> Bool {
        inbox?.due(AlertInbox.Kind(issue)) ?? true
    }

    private func markPosted(_ kinds: [AlertInbox.Kind]) {
        guard var next = inbox, !kinds.isEmpty else { return }
        next.sent(kinds)
        saveInbox(next)
    }
    private let pressureSource = DispatchSource.makeMemoryPressureSource(
        eventMask: [.normal, .warning, .critical], queue: .main)
    @ObservationIgnored private var watch = HealthWatch()
    @ObservationIgnored private var lastSent: [String: Date]
    @ObservationIgnored private var posting = false
    private(set) var pressure: DispatchSource.MemoryPressureEvent = []
    private(set) var active: [HealthSignal: Date] = [:]
    private(set) var checked: Date?
    private(set) var processes: ProcessReport?
    private(set) var incidents = PerformanceIncidents()
    private static let timelineKey = "performanceTimeline.v1"
    private(set) var timeline = PerformanceTimeline()
    private(set) var timelineProblem: String?
    private static let historyKey = "performanceHistory.v1"
    private(set) var diagnostics = PerformanceHistory()
    private(set) var patterns = [PerformanceHistory.Summary]()
    private(set) var historyProblem: String?
    @ObservationIgnored private var versions = [String: PerformanceHistory.App]()
    @ObservationIgnored private var checkedInstances = Set<String>()
    @ObservationIgnored private var historyGeneration = UUID()
    var requestedIncident: UUID?
    var requestedWriter: ProcessLoad?
    private(set) var appAlerts: AppAlertPreferences
    private(set) var responsePermission = false
    var automaticResponses: Bool {
        didSet {
            defaults.set(automaticResponses, forKey: "automaticResponses")
            responsePermission = automaticResponses && AXIsProcessTrusted()
            responseHistory.removeAll()
        }
    }
    @ObservationIgnored private var responseHistory = [String: (checked: Date, timeout: Bool, generation: UUID)]()
    @ObservationIgnored private var probing = false
    @ObservationIgnored private var lastProbe = Date.distantPast
    var processAdvice: String? {
        guard let issue = incidents.active.first else { return nil }
        return "\(issue.name) · \(issue.reason.rawValue)"
    }
    private(set) var quitResult: String?
    @ObservationIgnored private var quit: (app: NSRunningApplication, name: String, before: MacSample, watch: QuitObservation, incident: UUID?)?
    @ObservationIgnored private var latest: MacSample?
    @ObservationIgnored private var sampling = false
    private(set) var asking = false
    private(set) var problem: String?
    private(set) var notifications: Bool {
        didSet {
            defaults.set(notifications, forKey: "healthNotifications")
            if !notifications, var next = inbox, next.afterQuit {
                next.afterQuit = false
                saveInbox(next)
            }
        }
    }
    var reserve: StorageReserve {
        didSet { reserve.save(in: defaults) }
    }
    private(set) var pausedUntil: Date {
        didSet { defaults.set(pausedUntil, forKey: "healthPausedUntil") }
    }

    private var growthSince: Date?
    private(set) var liveReadings = [MacHealth.Item]()
    private(set) var observedChanges = MacHealth.Changes()
    var driveReading: MacHealth.Item?
    var batteryReading: MacHealth.Item?
    var paused: Bool { pausedUntil > (checked ?? .now) }
    private var pressureLevel: CarePerformance.Pressure {
        let level: CarePerformance.Pressure
        if pressure.contains(.critical) { level = .critical }
        else if pressure.contains(.warning) { level = .warning }
        else if pressure.contains(.normal) { level = .normal }
        else { level = .unknown }
        return level
    }

    var scanContext: CarePerformance.Context {
        let recent = latest.flatMap { (0...ProcessReport.maximumGap).contains(Date.now.timeIntervalSince($0.date)) ? $0 : nil }
        return .init(report: processes, pressure: pressureLevel, systemCPU: recent?.cpu, swapUsed: recent?.swapUsed)
    }

    var pressureText: String {
        if pressure.contains(.critical) { return "Critical" }
        if pressure.contains(.warning) { return "Warning" }
        return pressure.contains(.normal) ? "Normal" : "Listening"
    }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        automaticResponses = defaults.bool(forKey: "automaticResponses")
        appAlerts = defaults.data(forKey: "appAlertPreferences")
            .flatMap { try? JSONDecoder().decode(AppAlertPreferences.self, from: $0) } ?? .init()
        reserve = StorageReserve(preferences: defaults.dictionaryRepresentation())
        notifications = defaults.bool(forKey: "healthNotifications")
        pausedUntil = defaults.object(forKey: "healthPausedUntil") as? Date ?? .distantPast
        let saved = defaults.dictionary(forKey: "lastHealthNotifications") as? [String: Date] ?? [:]
        lastSent = saved.filter { !$0.key.hasPrefix("appLoad.") || Date.now.timeIntervalSince($0.value) < 3600 }
        pressureSource.setEventHandler { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.pressure = self.pressureSource.data
            }
        }
        pressureSource.activate()
        timeline = PerformanceTimeline(saved: defaults.data(forKey: Self.timelineKey))
        if timeline.unreadable {
            timelineProblem = "The saved timeline is unreadable. Recording is off. Clear the timeline to start again."
        } else if timeline.enabled {
            saveTimeline()
        }
        diagnostics = PerformanceHistory(saved: defaults.data(forKey: Self.historyKey))
        if diagnostics.unreadable {
            historyProblem = "Saved diagnostics could not be read. Recording is off. Clear history to start again."
        } else if diagnostics.enabled {
            saveHistory()
        }
    }

    func check(_ sample: MacSample, freeBytes: Int64?, diskUpdated: Date?, volume: UUID?,
               trends: StorageTrends, now: Date = .now) {
        latest = sample
        if quit != nil { compareQuit(sample) }
        watch.sample(at: now, freeBytes: freeBytes, reserve: reserve, cpu: sample.cpu, thermal: sample.thermal,
                     memoryWarning: !pressure.intersection([.warning, .critical]).isEmpty)
        checked = now
        if let diskUpdated, timeline.enabled,
           timeline.observe(at: now, cpu: sample.cpu, pressure: pressureLevel, thermal: sample.thermal,
                            swap: sample.swapUsed, free: freeBytes, diskDate: diskUpdated, report: processes) {
            saveTimeline()
        }
        if watch.active != active { active = watch.active }
        liveReadings = MacHealth.live(alerts: Set(active.keys), cpu: sample.cpu, heat: sample.thermal,
                                      pressure: pressureLevel, sampleDate: sample.date, free: freeBytes,
                                      diskDate: diskUpdated, reserve: reserve)
        observedChanges.observe(liveReadings, reserve: reserve, volume: volume, at: now)
        let rapid = trends.rapid
        let growth: Bool? = trends.recording && trends.current != nil ? trends.alert != nil : nil
        if let growth { growthSince = growth ? (growthSince ?? now) : nil }
        if var next = inbox {
            next.observeHealth(liveReadings, rapid: rapid, growth: growth, at: now)
            saveInbox(next)
        }
        if abs(now.timeIntervalSince(processes?.date ?? .distantPast)) >= 3 { refreshProcesses() }
        if let rapid {
            notify("rapidStorage", title: "Free space is falling quickly", body: rapid.estimate, since: rapid.since,
                   tracked: .rapidStorage, authorized: { trends.rapid != nil })
        } else if growth == true, let growthSince {
            notify("growth", title: "Storage growth",
                   body: "Review recent increases and open the matching cleanup tools in Storage.", since: growthSince,
                   tracked: .growth, authorized: { trends.recording && trends.alert != nil })
        }
        guard notifications, !posting, !active.isEmpty else { return }
        let pending = watch.notices(at: now, pausedUntil: pausedUntil, lastSent: lastSent).filter { due($0) }
        guard !pending.isEmpty else { return }
        posting = true
        Task { await post(pending) }
    }

    func trackQuit(_ app: NSRunningApplication, name: String, instance: String) {
        guard let latest, let watch = QuitObservation(requested: .now, baseline: latest.date) else {
            quit = nil
            quitResult = "Asked \(name) to quit. No recent reading for comparison."
            return
        }
        let incident = incidents.active.first { $0.instance == instance }
        quit = (app, name, latest, watch, incident?.id)
        quitResult = "Waiting for \(name) to quit…"
    }

    func dismissQuitResult() {
        quit = nil
        quitResult = nil
    }

    private func compareQuit(_ sample: MacSample) {
        guard var attempt = quit else { return }
        switch attempt.watch.observe(at: sample.date, terminated: attempt.app.isTerminated) {
        case .waiting, .sampling:
            quit = attempt
            if attempt.app.isTerminated { quitResult = "\(attempt.name) closed. Measuring system load…" }
            return
        case .ready:
            func memory(_ sample: MacSample) -> String {
                sample.memoryUsed?.formatted(.byteCount(style: .memory)) ?? "—"
            }
            quitResult = "Mac before and after quitting \(attempt.name) · CPU \(attempt.before.cpuText) → \(sample.cpuText) · Memory \(memory(attempt.before)) → \(memory(sample)). Other activity affects these readings."
        case .unavailable:
            quitResult = "Couldn’t compare \(attempt.name). The app stayed open or readings were interrupted."
        }
        if let id = attempt.incident, let quitResult {
            incidents.recordComparison(quitResult, for: id)
        }
        quit = nil
    }

    func clearIncidents() { incidents.clearRecent() }

    func resetTimeline(enabled: Bool) {
        timeline.reset(enabled: enabled)
        saveTimeline()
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
            timelineProblem = "Couldn’t save the timeline. Some readings may be unavailable after restart."
        }
    }

    func resetHistory(enabled: Bool) {
        historyGeneration = UUID()
        versions.removeAll()
        checkedInstances.removeAll()
        diagnostics.reset(enabled: enabled)
        saveHistory()
    }

    private func saveHistory() {
        patterns = diagnostics.summaries
        do {
            if let data = try diagnostics.archive() {
                defaults.set(data, forKey: Self.historyKey)
            } else {
                defaults.removeObject(forKey: Self.historyKey)
            }
            historyProblem = nil
        } catch {
            historyProblem = "Couldn’t save performance history. Some observations may be unavailable after restart."
        }
    }

    func setAppSilence(_ key: String, until: Date?) {
        appAlerts.set(key, until: until)
        defaults.set(try? JSONEncoder().encode(appAlerts), forKey: "appAlertPreferences")
    }

    func refreshProcesses() {
        guard !sampling else { return }
        sampling = true
        let apps = ProcessReport.visibleApps()
        let generation = diagnostics.enabled ? historyGeneration : nil
        let job = Task.detached(priority: .utility) { [apps, previous = processes, checkedInstances] in
            let report = ProcessReport.read(apps: apps, previous: previous)
            var identified = [String: PerformanceHistory.App]()
            if generation != nil {
                for load in report.apps where !checkedInstances.contains(load.main.instance) {
                    identified[load.main.instance] = PerformanceHistory.identify(load, bundle: apps[load.id]?.bundle)
                }
            }
            return (report, identified)
        }
        Task {
            let (report, identified) = await job.value
            processes = report
            sampling = false
            checkResponses(report)
            let timeouts = Set(responseHistory.compactMap { key, value in
                value.timeout && (0...90).contains(report.date.timeIntervalSince(value.checked)) ? key : nil
            })
            incidents.observe(report, pressure: active[.memory] != nil, timeouts: timeouts)
            if generation == historyGeneration {
                checkedInstances = Set(report.apps.map { $0.main.instance })
                versions = versions.filter { checkedInstances.contains($0.key) }
                for load in report.apps {
                    let key = load.main.instance
                    if let app = identified[key], load.current?.bundleIdentifier == app.bundleID { versions[key] = app }
                }
                // A probe begun before enabling or clearing can finish after the change.
                let timedOut = responseHistory.filter { $0.value.timeout && $0.value.generation == historyGeneration }
                    .mapValues { $0.checked }
                var next = diagnostics
                if next.observe(report, apps: versions, pressure: active[.memory] != nil, timeouts: timedOut) {
                    diagnostics = next
                    saveHistory()
                }
            }
            guard inbox != nil || (notifications && !paused) else { return }
            let eligible = incidents.alerts(in: report, preferences: appAlerts) { $0.alertKey }
            if var next = inbox {
                for (issue, _) in eligible.reversed() { inboxIncidents[AlertInbox.Kind(issue)] = issue.id }
                next.observeApps(eligible.map(\.issue), at: report.date)
                saveInbox(next)
            }
            guard notifications, !paused else { return }
            var queued = Set<AlertInbox.Kind>()
            for (issue, key) in eligible {
                let kind = AlertInbox.Kind(issue)
                if inbox != nil, !queued.insert(kind).inserted { continue }
                notify("appLoad." + key, title: "\(issue.name) · \(issue.reason.rawValue)",
                       body: "Review this app’s activity and helpers in Running Apps.",
                       since: issue.before.date, incident: issue.id, tracked: kind)
            }
        }
    }

    // Probe at most one app per sampling interval. A timeout already means two failed attempts.
    private func checkResponses(_ report: ProcessReport) {
        responsePermission = automaticResponses && AXIsProcessTrusted()
        guard responsePermission else { responseHistory.removeAll(); return }
        let eligible = report.apps.filter { $0.id != getpid() }
        let live = Set(eligible.map { $0.main.instance })
        responseHistory = responseHistory.filter { live.contains($0.key) && $0.value.checked <= report.date }
        guard !probing, abs(report.date.timeIntervalSince(lastProbe)) >= 3 else { return }
        func due(_ app: ProcessLoad) -> Date {
            guard let previous = responseHistory[app.main.instance] else { return .distantPast }
            return previous.checked.addingTimeInterval(previous.timeout ? 8 : 30)
        }
        guard let app = eligible.min(by: { due($0) < due($1) }), due(app) <= report.date else { return }
        probing = true
        lastProbe = report.date
        let generation = historyGeneration
        Task {
            defer { probing = false }
            let result = await Task.detached(priority: .utility) { app.main.response() }.value
            guard automaticResponses, app.current != nil, Date.now.timeIntervalSince(report.date) < 10 else { return }
            responseHistory[app.main.instance] = (.now, result == .timeout, generation)
        }
    }

    func togglePause() { pausedUntil = paused ? .distantPast : Date.now + 3600 }

    func notify(_ key: String, title: String, body: String, since: Date, incident: UUID? = nil,
                newOffer: Bool = false, tracked: AlertInbox.Kind? = nil,
                authorized: @escaping @MainActor () -> Bool = { true }) {
        guard authorized() else { return }
        let category: AlertInbox.Kind? = switch key {
        case "malware": .malware
        case "versions": .updates
        case "integrity": .integrity
        case "malwareUnavailable", "signatures": .coverage
        default: tracked
        }
        if let category, var next = inbox {
            if tracked == nil {
                next.observe(category, active: true, helper: false, at: since, newOffer: newOffer)
                saveInbox(next)
            }
            guard inbox?.due(category) == true else { return }
        }
        guard notifications, !paused else { return }
        if let last = lastSent[key], last >= since || Date.now.timeIntervalSince(last) < 3600 { return }
        lastSent[key] = .now
        Task {
            await verifyPermission()
            guard authorized(), notifications, !paused else { lastSent[key] = nil; return }
            if let category, inbox?.due(category) == false { lastSent[key] = nil; return }
            let content = UNMutableNotificationContent()
            if let incident {
                guard tracked != .unresponsive || (automaticResponses && AXIsProcessTrusted()),
                      incidents.active.contains(where: { $0.id == incident }),
                      let app = incidents.liveApp(for: incident, in: processes), let id = app.alertKey,
                      key == "appLoad." + id, !appAlerts.isSilenced(id, at: .now) else {
                    lastSent[key] = nil
                    return
                }
                content.userInfo = ["incident": incident.uuidString]
            }
            content.title = title
            content.body = body
            do {
                let request = UNNotificationRequest(identifier: "diskcove.\(key)", content: content, trigger: nil)
                try await UNUserNotificationCenter.current().add(request)
                if let category { markPosted([category]) }
                defaults.set(lastSent, forKey: "lastHealthNotifications")
            } catch {
                notifications = false
                lastSent[key] = nil
                problem = "Couldn’t send a notification. \(error.localizedDescription)"
            }
        }
    }

    func setNotifications(_ enabled: Bool) {
        problem = nil
        guard enabled else { notifications = false; pausedUntil = .distantPast; return }
        asking = true
        Task {
            defer { asking = false }
            do {
                let granted = try await UNUserNotificationCenter.current().requestAuthorization(options: [.alert])
                if granted { notifications = true } else { denied() }
            } catch { problem = error.localizedDescription }
        }
    }

    func verifyPermission() async {
        guard notifications else { return }
        let settings = await UNUserNotificationCenter.current().notificationSettings()
        if notifications && settings.authorizationStatus != .authorized && settings.authorizationStatus != .provisional {
            denied()
        }
    }

    private func denied() {
        notifications = false
        problem = "Allow TidyBeacon in System Settings → Notifications, then enable alerts here."
    }

    private func post(_ pending: [HealthSignal]) async {
        defer { posting = false }
        await verifyPermission()
        let issues = pending.filter { active[$0] != nil && due($0) }
        guard notifications, !paused, !issues.isEmpty else { return }
        let content = UNMutableNotificationContent()
        content.title = issues.map(\.rawValue).joined(separator: " · ")
        let storage = issues == [.storage]
        content.body = storage ? "Review your free space target and cleanup options in Storage." :
            "Open System Monitor → Health in TidyBeacon for details and suggestions."
        let request = UNNotificationRequest(identifier: storage ? "diskcove.storage" : "diskcove.health",
                                            content: content, trigger: nil)
        do {
            try await UNUserNotificationCenter.current().add(request)
            watch.didPost(issues)
            markPosted(issues.map { AlertInbox.Kind($0) })
            for issue in issues { lastSent[issue.rawValue] = Date() }
            defaults.set(lastSent, forKey: "lastHealthNotifications")
            problem = nil
        } catch {
            notifications = false
            problem = "Couldn’t send a notification. \(error.localizedDescription)"
        }
    }
}
