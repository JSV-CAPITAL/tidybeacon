import CoveCore
import SwiftUI

struct AlertInboxView: View {
    let metrics: Metrics
    @Environment(Workspace.self) private var workspace
    @Environment(\.scenePhase) private var phase
    @State private var confirming = false
    @State private var approved = false
    @State private var selectedDrop: StorageTimeline.BackgroundDrop?
    private enum ClearAction: Equatable { case history, disable, warnings, folder(TrackedFolder), details(TrackedFolder) }
    @State private var clearing: ClearAction?
    private var drops: [StorageTimeline.BackgroundDrop] {
        guard health.inbox?.keepDiskHistory == true else { return [] }
        return maintenance.helperStatus?.diskHistory() ?? []
    }
    private var health: HealthMonitor { metrics.health }
    private var maintenance: Maintenance { workspace.maintenance }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                HStack {
                    Label("Alert Inbox", systemImage: "bell").font(.title2.bold())
                    Spacer()
                    Button("Refresh") { refresh() }
                    Toggle("Keep alerts on this Mac", isOn: Binding(get: { health.inbox != nil }, set: {
                        if $0 { health.saveInbox(AlertInbox()) } else { confirming = true }
                    })).toggleStyle(.switch)
                }
                Text("Keep one summary per category until you switch this off. No filenames, app names or threat details are copied here. Acknowledging an alert leaves the original finding available for review.")
                    .foregroundStyle(.secondary)
                if let problem = health.inboxProblem {
                    Label(problem, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                }
                CoverageRetry(metrics: metrics).disabled(workspace.locked)
                if let inbox = health.inbox {
                    controls(inbox)
                    diskLoss(inbox)
                    if inbox.entries.isEmpty {
                        Text("No alerts recorded yet. Check Monitoring coverage to see what was checked.")
                            .foregroundStyle(.secondary)
                    }
                    let now = health.checked ?? .now
                    let improvements = MacHealth(health.liveReadings, at: now, changes: health.observedChanges).improvements
                    ForEach(inbox.entries) { entry in row(entry, now: now, improvements: improvements) }
                } else {
                    Text("Turn this on for local storage, performance, protection and scheduled update alerts. It doesn’t enable any checks, send notifications or register a helper.")
                }
            }.font(.callout).padding(1)
        }
        .task(id: phase) {
            refresh()
            if phase == .active { await health.verifyPermission() }
        }
        .alert("Turn off and clear Alert Inbox?", isPresented: $confirming) {
            Button("Cancel", role: .cancel) {}
            Button("Turn Off and Clear", role: .destructive) { saveDiskOptions(nil) }
        } message: {
            Text("Clears summaries and background disk-loss history. Stops rapid disk warnings and notifications after quit. Other checks, original findings and quarantine stay unchanged.")
        }
        .sheet(item: $selectedDrop) { drop in
            BackgroundDropView(id: drop.id, metrics: metrics)
        }
    }

    private func refresh() {
        let helper = maintenance.helper
        health.loadInbox(helper)
        maintenance.helperStatus = helper.status
        approved = helper.mode == .enabled && BackgroundProtectionView.registrationState() == .approved
    }

    private func saveDiskOptions(_ next: AlertInbox?) {
        health.saveInbox(next)
        maintenance.helperStatus = maintenance.helper.status
    }

    private func controls(_ inbox: AlertInbox) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Live trends, CPU, memory, app incidents and update checks require the app to be open. Response checks require opt-in and Accessibility access. Escalation can reopen review once per episode.")
                .foregroundStyle(.secondary)
            Toggle("Notify me after quitting TidyBeacon", isOn: Binding(get: { health.inbox?.afterQuit == true }, set: {
                if $0 { refresh() }
                guard var next = health.inbox, !$0 || (approved && health.notifications) else { return }
                next.afterQuit = $0
                health.saveInbox(next)
            })).toggleStyle(.switch).disabled(!inbox.afterQuit && (!approved || !health.notifications))
            Text("While signed in, the optional helper can send a generic notice after a check, usually every 15 minutes. Alerts are grouped, at most once per category per hour. Checks can be delayed.")
                .foregroundStyle(.secondary)
            if !approved {
                Text("After-quit checks are inactive. Check Protection after quit and Login Items.")
            } else {
                HelperCompatibility(status: maintenance.helperStatus)
            }
            if !health.notifications {
                Text("Local alerts are on. Enable macOS notifications in Health for banners.")
            } else if health.paused {
                Text("Notifications paused until \(health.pausedUntil.formatted()).")
            }
            if inbox.deliveryFailed {
                Label("Background delivery was unavailable. Check notification permissions and helper registration.", systemImage: "bell.slash")
                    .foregroundStyle(.orange)
            }
            if let status = maintenance.helperStatus, let issue = status.signatureIssue {
                Text("Last helper check · \(status.date.formatted()) · \(issue.message)").foregroundStyle(.orange)
            }
            if let status = maintenance.helperStatus, status.incomplete {
                Text(status.engineUnavailable ? "ClamAV or its signatures were unavailable during the last helper check." :
                        "The last helper check was incomplete. Review coverage and any pending batches.").foregroundStyle(.orange)
            }
            HStack {
                Button("Health Settings") { workspace.monitorTab = .health }
                Button("Monitoring Coverage") { workspace.page = .malware }
                if health.notifications {
                    Button(health.paused ? "Resume Alerts" : "Snooze All 1 hr") { health.togglePause() }
                }
            }.disabled(workspace.locked)
        }.frame(maxWidth: .infinity, alignment: .leading).padding(14).panel()
    }

    private func diskLoss(_ inbox: AlertInbox) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Toggle("Warn about rapid disk loss after quit", isOn: Binding(get: { health.inbox?.warnOnDiskLoss == true }, set: {
                if $0 { refresh() }
                guard var next = health.inbox, !$0 || approved else { return }
                if !$0 && next.keepDiskHistory { clearing = .warnings; return }
                next.warnOnDiskLoss = $0
                saveDiskOptions(next)
            })).toggleStyle(.switch).disabled(!inbox.warnOnDiskLoss && !approved)
            Text("When enabled, the helper checks your \(health.reserve.label) reserve. This option also warns of drops of at least 2 GiB averaging 100 MB/min or more. Banners need separate approval.")
            Text("Compares checks 10–30 minutes apart on the same volume and reserve. Keeps the latest comparison and a local volume fingerprint. Sleep or delays can interrupt coverage. Losses between checks can go undetected.")
                .foregroundStyle(.secondary)
            if inbox.warnOnDiskLoss, approved {
                if let status = maintenance.helperStatus, let disk = status.disk {
                    if let drop = disk.drop, let minutes = disk.minutes {
                        Text("At \(status.date.formatted()) · \(bytes(drop)) lost over \(minutes, format: .number.precision(.fractionLength(1))) min")
                    } else {
                        Text("Baseline at \(status.date.formatted()). Waiting for a comparable check.")
                    }
                } else {
                    Text("No baseline available. A helper check needs free space, volume size and identity.")
                }
            }
            if inbox.warnOnDiskLoss { history(inbox) }
        }.frame(maxWidth: .infinity, alignment: .leading).padding(14).panel()
        .alert(clearTitle, isPresented: Binding(
            get: { clearing != nil }, set: { if !$0 { clearing = nil } }
        ), presenting: clearing) { action in
            Button("Cancel", role: .cancel) {}
            Button(action == .history ? "Clear History" : "Turn Off and Clear", role: .destructive) {
                guard var next = health.inbox else { return }
                switch action {
                case .folder(let folder):
                    changeMeasurement(folder, enabled: false)
                case .details(let folder):
                    changeDetails(folder, enabled: false)
                case .warnings:
                    next.warnOnDiskLoss = false
                    saveDiskOptions(next)
                case .disable:
                    next.keepDiskHistory = false
                    saveDiskOptions(next)
                case .history:
                    do { try maintenance.helper.clearDiskHistory() }
                    catch { workspace.error = "Couldn’t clear disk-loss history. Refresh the inbox and try again." }
                    refresh()
                }
            }
        } message: { action in
            if case .folder(let folder) = action {
                Text("Stops measuring \(folder.name) after quit and clears its saved totals and details. Other folders and disk-loss alerts stay in place.")
            } else if case .details(let folder) = action {
                Text("Removes individual readings for \(folder.name) from saved helper alerts and stops recording them. Folder totals, live history and the resources themselves stay in place.")
            } else {
                Text(action == .history ? "Also clears helper folder totals and individual readings. Recording resumes with the next baseline." :
                     "Also turns off after-quit folder measurements and clears their totals and individual readings. Other histories and alert summaries stay in place.")
            }
        }
    }

    private var clearTitle: String {
        if case .details = clearing { return "Stop and clear individual readings?" }
        if case .folder = clearing { return "Stop measuring this folder after quit?" }
        return "Clear background disk-loss history?"
    }

    private func changeMeasurement(_ folder: TrackedFolder, enabled: Bool) {
        refresh()
        guard var next = health.inbox, !enabled || approved else { return }
        do {
            try next.setMeasurement(folder, enabled: enabled, home: maintenance.home, ignoring: workspace.ignored)
            saveDiskOptions(next)
        } catch {
            workspace.error = "Check that this folder exists, belongs to you, is local and accessible, and doesn’t overlap an ignored or measured folder."
        }
    }

    private func changeDetails(_ folder: TrackedFolder, enabled: Bool) {
        refresh()
        guard var next = health.inbox, !enabled || approved else { return }
        do {
            try next.setResourceTracking(folder, enabled: enabled)
            saveDiskOptions(next)
        } catch {
            workspace.error = "Refresh the inbox and check that this managed folder is enabled."
        }
    }

    private func measurements(_ inbox: AlertInbox) -> some View {
        let folders = inbox.measuredFolders
        return DisclosureGroup("Measure folders after quit (\(folders.count) of \(AlertInbox.folderLimit))") {
            VStack(alignment: .leading, spacing: 6) {
                Text("Choose up to three presets independently of live Storage history. At each disk check the helper reads metadata only. It saves the category, folder identity and recent totals on this Mac. No filenames or contents. Turning a folder off clears its totals.")
                Text("Up to 50,000 entries and about four seconds per folder. Incomplete totals are discarded. Managed disks, VMs, runs and worktrees are inspection-only.")
                if folders.contains(where: \.managed) {
                    Text("Optional individual readings keep fingerprints and allocated sizes of up to 16 disks, runs or worktrees per folder per check for seven days. Names stay out of history. Partial checks can keep individual readings even when totals are unavailable.")
                        .foregroundStyle(.secondary)
                }
                ForEach(TrackedFolder.presets, id: \.self) { folder in
                    let on = folders.contains(folder)
                    Toggle(isOn: Binding(get: { on }, set: { enabled in
                        if enabled { changeMeasurement(folder, enabled: true) } else { clearing = .folder(folder) }
                    })) {
                        Text(folder.name)
                        Text(shortPath(folder.location(in: maintenance.home))).lineLimit(1).truncationMode(.middle)
                    }.disabled(!on && (!approved || folders.count >= AlertInbox.folderLimit))
                    if on {
                        if folder.managed {
                            let detailed = inbox.detailedFolders.contains(folder)
                            Toggle("Track individual changes after quit", isOn: Binding(get: { detailed }, set: { enabled in
                                if enabled { changeDetails(folder, enabled: true) } else { clearing = .details(folder) }
                            }))
                            .accessibilityLabel("Track individual changes in \(folder.name) after quit")
                            .disabled(!detailed && !approved).padding(.leading, 20)
                        }
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                if let status = maintenance.helperStatus, let issue = status.folderIssues?[folder] {
                                    Text("\(status.date.formatted()) · \(issue.reason)").foregroundStyle(.orange)
                                }
                                if let last = maintenance.helperStatus?.lastMeasurement(folder) {
                                    Text("Last complete check · \(last.formatted())")
                                } else {
                                    Text("No complete helper measurement in the last seven days.")
                                }
                            }
                            Spacer()
                            CoverageRetry(metrics: metrics, folder: folder).disabled(workspace.locked)
                        }.padding(.leading, 20)
                    }
                }
            }.fixedSize(horizontal: false, vertical: true)
        }
    }

    @ViewBuilder private func history(_ inbox: AlertInbox) -> some View {
        Divider()
        HStack {
            Toggle("Keep seven days of background disk loss", isOn: Binding(get: {
                health.inbox?.keepDiskHistory == true
            }, set: { enabled in
                guard enabled else { clearing = .disable; return }
                refresh()
                guard approved, var next = health.inbox, next.warnOnDiskLoss else { return }
                next.keepDiskHistory = true
                saveDiskOptions(next)
            })).toggleStyle(.switch).disabled(!inbox.keepDiskHistory && !approved)
            Spacer()
            if !drops.isEmpty || maintenance.helperStatus?.oldestLoss != nil {
                Button("Clear History…") { clearing = .history }
            }
        }
        Text("Up to 32 rapid drops on this Mac. Saves times, free space, capacity, reserve and a volume fingerprint. Turning off history, rapid warnings or the helper clears these records, folder totals and individual readings.")
            .foregroundStyle(.secondary)
        if inbox.keepDiskHistory {
            measurements(inbox)
            if drops.isEmpty {
                Text("No saved drops. History starts with the next helper baseline.").foregroundStyle(.secondary)
            } else {
                DisclosureGroup("Saved drops (\(drops.count))") {
                    ForEach(drops) { drop in
                        HStack {
                            Text(drop.warningDate.formatted())
                            Spacer()
                            Text("\(bytes(drop.event.loss)) lost").monospacedDigit()
                            Button("Investigate…") { selectedDrop = drop }.disabled(workspace.locked)
                                .accessibilityLabel("Investigate drop on \(drop.warningDate.formatted())")
                        }
                    }
                }
            }
        }
    }

    private func row(_ entry: AlertInbox.Entry, now: Date, improvements: [MacHealth.Change]) -> some View {
        let urgent = entry.urgentAt != nil || [.storage, .thermal, .malware].contains(entry.kind)
        let linked = entry.kind == .backgroundLoss ? drops.first { $0.warningDate == entry.date } : nil
        let title: String = switch entry.kind {
        case .storage: "Below your free-space target"
        case .rapidStorage: "Free space falling quickly"
        case .backgroundLoss: "Rapid disk loss between background checks"
        case .growth: "Unusual storage growth"
        case .cpu: "Sustained CPU load"
        case .memory: "Memory pressure"
        case .appLoad: "Sustained app load"
        case .unresponsive: "Two app response checks timed out"
        case .thermal: "High thermal pressure"
        case .malware: "ClamAV flagged files · Review before opening"
        case .integrity: "App or helper changed · Signature check only"
        case .startup: "Review launch jobs"
        case .coverage: "Protection check incomplete"
        case .updates: "Scheduled update check · Review offers or gaps"
        }
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(title).font(.headline)
                Spacer()
                if !entry.active { Text("No longer observed") }
                else if entry.acknowledged { Text("Acknowledged") }
                else if let until = entry.snoozedUntil, until > now { Text("Snoozed until \(until.formatted())") }
                else { Text(urgent ? "High priority" : "Review").foregroundStyle(urgent ? Color.red : Color.orange) }
            }
            Text("\(entry.fromHelper ? "Background helper" : "TidyBeacon") · \(entry.date.formatted(date: .abbreviated, time: .standard))")
                .foregroundStyle(.secondary)
            if entry.kind == .startup {
                if let event = workspace.maintenance.startupMonitor?.event, event.date == entry.date {
                    Text(event.explanation)
                } else {
                    Text("Details unavailable. Open Background Items for a fresh check.")
                }
                Text("First verified means earlier coverage was missing. A change alone cannot identify malware.")
                    .foregroundStyle(.secondary)
            }
            if let urgentAt = entry.urgentAt, urgentAt > entry.date {
                Text("Escalated · \(urgentAt.formatted())")
            }
            if let ended = entry.endedAt {
                if let change = improvements.first(where: { $0.id == entry.kind.signal && $0.date == ended }) {
                    Text("Improved · \(change.before) → \(change.after) · \(ended.formatted())")
                } else if let linked, linked.event.status == .recovered {
                    Text("Free space recovered by \(linked.event.last.date.formatted()).").foregroundStyle(.secondary)
                } else if entry.kind.signal != nil || [.appLoad, .unresponsive, .growth, .rapidStorage, .backgroundLoss].contains(entry.kind) {
                    Text("Alert ended \(ended.formatted()). Recovery unconfirmed.")
                        .foregroundStyle(.secondary)
                }
            } else if entry.kind == .rapidStorage || entry.kind == .growth {
                if !metrics.trends.recording || metrics.trends.current == nil {
                    Text("Storage readings paused or unavailable. Review the earlier warning in Storage.")
                } else if entry.kind == .rapidStorage, let rapid = metrics.trends.rapid {
                    Text(rapid.estimate)
                }
            } else if entry.kind == .memory, health.pressure.isEmpty {
                Text("Waiting for a new macOS pressure reading.")
            }
            HStack {
                switch entry.kind {
                case .storage:
                    Button("Refresh Storage") { metrics.refresh(); workspace.monitorTab = .storage }
                case .backgroundLoss:
                    if let linked {
                        Button("Investigate \(bytes(linked.event.loss)) Drop…") { selectedDrop = linked }
                    } else {
                        Button("Review Current Storage") { metrics.refresh(); workspace.monitorTab = .storage }
                        Text("No saved interval for this alert.").foregroundStyle(.secondary)
                    }
                case .rapidStorage, .growth:
                    Button("Investigate Storage…") { metrics.refresh(); workspace.monitorTab = .storage }
                case .cpu, .memory, .appLoad, .unresponsive:
                    Button("Review Running Apps…") {
                        health.requestedIncident = health.inboxIncidents[entry.kind]
                        workspace.monitorTab = .apps
                    }
                case .thermal:
                    Button("Live Readings") { workspace.monitorTab = .system }
                case .coverage, .malware:
                    Button("Review and Rescan…") { workspace.page = .malware }
                case .updates:
                    Button("Review App Updates…") { workspace.page = .updates }
                case .startup:
                    Button("Review Background Items…") {
                        workspace.maintenance.reviewStartup(workspace)
                    }
                case .integrity:
                    Button("Review Signatures…") { workspace.page = .integrity }
                }
                Spacer()
                if entry.active && !entry.acknowledged {
                    Button("Snooze 1 hr") {
                        guard var next = health.inbox else { return }
                        next.snooze(entry)
                        health.saveInbox(next)
                    }.disabled(!entry.pending(at: now)).accessibilityLabel("Snooze \(title) for one hour")
                    Button("Acknowledge") {
                        guard var next = health.inbox else { return }
                        next.acknowledge(entry)
                        health.saveInbox(next)
                    }.accessibilityLabel("Acknowledge \(title)")
                }
            }.disabled(workspace.locked)
        }.padding(14).panel()
    }
}

struct CoverageRetry: View {
    let metrics: Metrics
    var folder: TrackedFolder?
    @State private var showing = false

    var body: some View {
        Button(folder.map { "Test \($0.name)…" } ?? "Test Monitoring Coverage…") { showing = true }
            .sheet(isPresented: $showing) {
                StorageCoverageTest(metrics: metrics, folder: folder ?? .downloads)
            }
    }
}

private struct StorageCoverageTest: View {
    let metrics: Metrics
    @State var folder: TrackedFolder
    @Environment(Workspace.self) private var workspace
    @Environment(\.dismiss) private var dismiss
    @State private var checking = false
    @State private var subfolder: URL?
    @State private var result: String?
    @State private var issue: SpaceInventory.CoverageIssue?
    @State private var disk: Disk?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Test Monitoring Coverage").font(.title2.bold())
            Text("Read metadata once in this app. Nothing is saved or enabled. The helper can have different access after quit. A test never fills a gap in a past drop.")
            Picker("Folder", selection: $folder) {
                ForEach(TrackedFolder.presets, id: \.self) { Text($0.name).tag($0) }
            }.disabled(checking)
            Text(shortPath(subfolder ?? folder.location(in: workspace.maintenance.home))).textSelection(.enabled)
            if folder == .downloads || folder == .movies {
                HStack {
                    Button("Choose Smaller Folder…") { chooseSubfolder() }
                    if subfolder != nil {
                        Button("Use Full Preset") { subfolder = nil; reset() }
                    }
                }.disabled(checking)
                Text("Subfolders are tested here only. After-quit monitoring always uses the full preset.")
            }
            Text("Up to 50,000 entries and four seconds. Folder totals are for inspection only.").foregroundStyle(.secondary)
            if let result { Text(result).fontWeight(.medium) }
            if let issue {
                Text(issue.reason).foregroundStyle(.orange)
                switch issue {
                case .replaced:
                    Text("Inspect the replacement. To approve it, turn off the old folder in Alert Inbox and select it again.")
                case .excluded:
                    Text("Check the Ignore List and folder overlap. Excluded paths stay protected.")
                case .entryLimit, .timeLimit, .unsupported:
                    Text("Try another preset or test a smaller local folder in Downloads or Movies. For separate live tracking, use Storage → Add Folder.")
                default:
                    Text("Check folder access and availability, then test again.")
                }
            }
            if let disk, let point = disk.reading, disk.volume != nil {
                let reserve = metrics.health.reserve
                Text("At \(point.date.formatted()) · \(bytes(point.free)) free · \(reserve.label) reserve")
                if let amount = reserve.shortfall(free: disk.available, total: disk.total) {
                    Text("At this reading you needed \(bytes(amount)) more. Plan Cleanup rechecks current space before setting a goal. Trash still occupies storage.")
                } else if point.free >= reserve.bytes {
                    Text("Your reserve was met at this reading.")
                } else {
                    Text("Choose a smaller reserve in Storage.")
                }
            }
            HStack {
                if checking {
                    ProgressView().controlSize(.small)
                    Button("Cancel Test") { checking = false }
                } else {
                    Button(result == nil && issue == nil ? "Test Now" : "Test Again") { checking = true }
                        .disabled(workspace.locked)
                }
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
            }
        }.padding(22).frame(width: 480).fixedSize(horizontal: false, vertical: true)
        .onChange(of: folder) { subfolder = nil; reset() }
        .task(id: checking) {
            guard checking else { return }
            reset()
            let rules = workspace.ignored
            let inbox = metrics.health.inbox ?? AlertInbox()
            guard rules == IgnoreList(defaults: .standard), metrics.health.inboxProblem == nil else {
                result = "Refresh your settings before testing."
                checking = false
                return
            }
            let work = Task.detached(priority: .utility) { [folder, subfolder, home = workspace.maintenance.home] in
                try inbox.testCoverage(folder, home: home, ignoring: rules, subfolder: subfolder)
            }
            let outcome = await withTaskCancellationHandler { await work.result } onCancel: { work.cancel() }
            guard !Task.isCancelled else { return }
            checking = false
            guard rules == workspace.ignored, rules == IgnoreList(defaults: .standard),
                  inbox.measuredFolders == (metrics.health.inbox?.measuredFolders ?? []) else {
                result = "Settings changed. Test again."
                return
            }
            disk = Disk()
            switch outcome {
            case .success(let size): result = "Complete in this app · \(bytes(size)) allocated"
            case .failure(let error): issue = error as? SpaceInventory.CoverageIssue ?? .inaccessible
            }
        }
    }

    private func chooseSubfolder() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.resolvesAliases = false
        panel.directoryURL = folder.location(in: workspace.maintenance.home)
        panel.message = "Choose a local subfolder of \(folder.name) for this test only."
        if panel.runModal() == .OK, let selected = panel.url {
            subfolder = selected
            reset()
        }
    }

    private func reset() {
        result = nil
        disk = nil
        issue = nil
    }
}
