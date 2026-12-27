import CoveCore
import SwiftUI
import UserNotifications

@MainActor @Observable
final class HealthMonitor {
    static let limits = [5, 10, 20, 30, 50, 60, 100, 250, 500]
    private let defaults: UserDefaults
    private let pressureSource = DispatchSource.makeMemoryPressureSource(
        eventMask: [.normal, .warning, .critical], queue: .main)
    @ObservationIgnored private var watch = HealthWatch()
    @ObservationIgnored private var lastSent: [String: Date]
    @ObservationIgnored private var posting = false
    private(set) var pressure: DispatchSource.MemoryPressureEvent = []
    private(set) var active: [HealthSignal: Date] = [:]
    private(set) var checked: Date?
    private(set) var processes: ProcessReport?
    private(set) var processAdvice: String?
    private(set) var quitResult: String?
    @ObservationIgnored private var quit: (app: NSRunningApplication, name: String, before: MacSample, watch: QuitObservation)?
    @ObservationIgnored private var latest: MacSample?
    @ObservationIgnored private var processSince: Date?
    @ObservationIgnored private var sampling = false
    private(set) var asking = false
    private(set) var problem: String?
    private(set) var notifications: Bool {
        didSet { defaults.set(notifications, forKey: "healthNotifications") }
    }
    var limitGB: Int {
        didSet { defaults.set(limitGB, forKey: "healthStorageGB") }
    }
    private(set) var pausedUntil: Date {
        didSet { defaults.set(pausedUntil, forKey: "healthPausedUntil") }
    }

    var growth: String? {
        didSet {
            if oldValue == nil && growth != nil { growthSince = .now }
            if growth == nil { growthSince = nil }
        }
    }
    private var growthSince: Date?
    var alertCount: Int { active.count + (growth == nil ? 0 : 1) + (processAdvice == nil ? 0 : 1) }
    var summary: String {
        if growth != nil && alertCount == 1 { return "Rapid storage growth" }
        if processAdvice != nil && alertCount == 1 { return "Sustained app load" }
        if let issue = active.keys.first, alertCount == 1 { return issue.rawValue }
        if alertCount > 1 { return "\(alertCount) active alerts" }
        return checked == nil ? "Checking…" : "No active alerts"
    }
    var paused: Bool { pausedUntil > (checked ?? .now) }
    var pressureText: String {
        if pressure.contains(.critical) { return "Critical" }
        if pressure.contains(.warning) { return "Warning" }
        return pressure.contains(.normal) ? "Normal" : "Listening"
    }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        let limit = defaults.integer(forKey: "healthStorageGB")
        limitGB = Self.limits.contains(limit) ? limit : 20
        notifications = defaults.bool(forKey: "healthNotifications")
        pausedUntil = defaults.object(forKey: "healthPausedUntil") as? Date ?? .distantPast
        lastSent = defaults.dictionary(forKey: "lastHealthNotifications") as? [String: Date] ?? [:]
        pressureSource.setEventHandler { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.pressure = self.pressureSource.data
            }
        }
        pressureSource.activate()
    }

    func check(_ sample: MacSample, freeBytes: Int64?, now: Date = .now) {
        latest = sample
        if quit != nil { compareQuit(sample) }
        watch.sample(at: now, freeBytes: freeBytes, limitGB: limitGB, cpu: sample.cpu, thermal: sample.thermal,
                     memoryWarning: !pressure.intersection([.warning, .critical]).isEmpty)
        checked = now
        if watch.active != active { active = watch.active }
        if abs(now.timeIntervalSince(processes?.date ?? .distantPast)) >= 3 { refreshProcesses() }
        if growth != nil, let growthSince {
            notify("growth", title: "Rapid storage growth",
                   body: "Review recent increases and open the matching cleanup tools in Storage.", since: growthSince)
        }
        guard notifications, !posting, !active.isEmpty else { return }
        let pending = watch.notices(at: now, pausedUntil: pausedUntil, lastSent: lastSent)
        guard !pending.isEmpty else { return }
        posting = true
        Task { await post(pending) }
    }

    func trackQuit(_ app: NSRunningApplication, name: String) {
        guard let latest, let watch = QuitObservation(requested: .now, baseline: latest.date) else {
            quit = nil
            quitResult = "Asked \(name) to quit. No recent reading for comparison."
            return
        }
        quit = (app, name, latest, watch)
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
        quit = nil
    }

    func refreshProcesses() {
        guard !sampling else { return }
        sampling = true
        let apps = ProcessReport.visibleApps()
        let job = Task.detached(priority: .utility) { [apps, previous = processes] in
            ProcessReport.read(apps: apps, previous: previous)
        }
        Task {
            let report = await job.value
            processes = report
            sampling = false
            let heavy = report.apps.filter(\.sustained).max { ($0.cpu ?? 0) < ($1.cpu ?? 0) }
            if let heavy {
                processAdvice = "\(heavy.name) has used at least 80% of one CPU core for a minute. Check for work you can pause."
                let since = processSince ?? report.date
                processSince = since
                notify("appLoad", title: "Sustained app load",
                       body: "Review CPU usage in System Monitor → Running Apps.", since: since)
            } else {
                processAdvice = nil
                processSince = nil
            }
        }
    }

    func togglePause() { pausedUntil = paused ? .distantPast : Date.now + 3600 }

    func notify(_ key: String, title: String, body: String, since: Date) {
        guard notifications, !paused else { return }
        if let last = lastSent[key], last >= since || Date.now.timeIntervalSince(last) < 3600 { return }
        lastSent[key] = .now
        Task {
            await verifyPermission()
            guard notifications, !paused else { lastSent[key] = nil; return }
            let content = UNMutableNotificationContent()
            content.title = title
            content.body = body
            do {
                let request = UNNotificationRequest(identifier: "diskcove.\(key)", content: content, trigger: nil)
                try await UNUserNotificationCenter.current().add(request)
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
        let issues = pending.filter { active[$0] != nil }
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
            for issue in issues { lastSent[issue.rawValue] = Date() }
            defaults.set(lastSent, forKey: "lastHealthNotifications")
            problem = nil
        } catch {
            notifications = false
            problem = "Couldn’t send a notification. \(error.localizedDescription)"
        }
    }
}
