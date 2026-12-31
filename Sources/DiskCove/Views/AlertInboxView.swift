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
                Text("Keep one summary per category until you switch this off. Summaries omit filenames, app names and threat details. Acknowledging an alert leaves the original finding available for review.")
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
            Toggle("Warn about disk loss after quit", isOn: Binding(get: { health.inbox?.warnOnDiskLoss == true }, set: {
                if $0 { refresh() }
                guard var next = health.inbox, !$0 || approved else { return }
                if !$0 && next.keepDiskHistory { clearing = .warnings; return }
                next.warnOnDiskLoss = $0
                saveDiskOptions(next)
            })).toggleStyle(.switch).disabled(!inbox.warnOnDiskLoss && !approved)
            Text("Warn for a drop of 2 GiB or more at 100 MB/min, or if two declines of at least 50 MB/min put your \(health.reserve.label) reserve within an hour at the slower pace. Banners need separate approval.")
            Text("Compares checks 10–30 minutes apart on the same volume and reserve. Keeps the latest comparison and a local volume fingerprint. Sleep or delays can interrupt coverage. Losses between checks can go undetected.")
                .foregroundStyle(.secondary)
            if inbox.warnOnDiskLoss, approved {
                if let status = maintenance.helperStatus, let disk = status.disk {
                    if let drop = disk.drop, let minutes = disk.minutes {
                        Text("At \(status.date.formatted()) · \(bytes(drop)) lost over \(minutes, format: .number.precision(.fractionLength(1))) min")
                        if let estimate = disk.reserveMinutes {
                            Text("At that pace the reserve was about \(estimate.rounded(.up), format: .number) min away. Open Storage to check free space now.")
                                .foregroundStyle(.orange)
                        }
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
                Text("Choose up to three locations independently of live Storage history. The helper saves folder identities, times and totals on this Mac. A tested subfolder also saves its relative path. No file lists or contents. Turning a folder off clears its measurements and path.")
                Text("Up to 50,000 entries and about four seconds per folder per check. Larger folders resume in later checks. Only single-pass totals aligned to a drop count toward explained loss. Managed disks, VMs, runs and worktrees are inspection-only.")
                if !folders.isEmpty, let status = maintenance.helperStatus, !status.compatible {
                    Text("Waiting for a report from this helper version. If checks don’t resume, review Protection after quit.").foregroundStyle(.orange)
                }
                if folders.contains(where: \.managed) {
                    Text("Optional individual readings keep fingerprints and allocated sizes of up to 1,024 disks, runs or worktrees per folder, with the 32 largest matched changes shown per folder. Readings expire within seven days. Names stay out of history. Partial checks can keep individual readings even when totals are unavailable.")
                        .foregroundStyle(.secondary)
                }
                ForEach(TrackedFolder.presets, id: \.self) { preset in
                    let folder = inbox.measurement(in: preset) ?? preset
                    let on = folders.contains(folder)
                    Toggle(isOn: Binding(get: { on }, set: { enabled in
                        if enabled { changeMeasurement(folder, enabled: true) } else { clearing = .folder(folder) }
                    })) {
                        Text(folder.name).lineLimit(1).truncationMode(.middle)
                        Text(shortPath(folder.location(in: maintenance.home))).lineLimit(1).truncationMode(.middle)
                    }.disabled(!on && (!approved || folders.count >= AlertInbox.folderLimit))
                    if on {
                        if folder != preset {
                            Text("Only this subfolder of \(preset.name) is monitored. Turn it off before enabling the full folder.").foregroundStyle(.secondary)
                        }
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
                                    Text("Last attempt · \(status.date.formatted()) · \(issue.reason)").foregroundStyle(.orange)
                                    if status.repeatedGaps?.contains(folder) == true {
                                        Text("Two checks in a row were incomplete. Test a smaller local folder within \(preset.name) to narrow future measurements.")
                                    }
                                }
                                if let progress = maintenance.helperStatus?.progress(in: folder) {
                                    Text("In progress · \(progress.entries) entries checked since \(progress.started.formatted()). Continues at the next check.")
                                }
                                if let survey = maintenance.helperStatus?.recentSurvey(in: folder) {
                                    Text("Across checks · \(bytes(survey.bytes)) · \(survey.started.formatted()) to \(survey.ended.formatted())")
                                    if let change = survey.change, change > 0 {
                                        Text("Possible contributor · \(bytes(change)) growth since the prior survey. Excluded from confirmed changes.")
                                    }
                                }
                                if let last = maintenance.helperStatus?.lastMeasurement(folder) {
                                    Text("Last complete check · \(last.formatted())")
                                } else {
                                    Text("No complete single-pass check in seven days.")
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
        Text("Up to 32 disk drops on this Mac. Saves times, free space, capacity, reserve and a volume fingerprint. Turning off history, disk warnings or the helper clears these records, folder totals and individual readings.")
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
        case .backgroundLoss: linked?.reserveMinutes != nil ? "Disk growth threatened your reserve" : "Disk loss between background checks"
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
    @Environment(Workspace.self) private var workspace

    var body: some View {
        Button(folder.map { $0 == $0.monitoringPreset ? "Test \($0.name)…" : "Test Subfolder…" } ?? "Test Monitoring Coverage…") { showing = true }
            .sheet(isPresented: $showing) {
                let preset = folder?.monitoringPreset ?? .downloads
                StorageCoverageTest(metrics: metrics, folder: preset,
                                    subfolder: folder == preset ? nil : folder?.location(in: workspace.maintenance.home))
            }
    }
}

struct StorageCoverageTest: View {
    let metrics: Metrics
    @State var folder: TrackedFolder
    @State var subfolder: URL?
    @Environment(Workspace.self) private var workspace
    @Environment(\.dismiss) private var dismiss
    @State private var checking = false
    @State private var test: AlertInbox.CoverageTest?
    @State private var approved = false
    @State private var confirming = false
    @State private var result: String?
    @State private var issue: SpaceInventory.CoverageIssue?
    @State private var disk: Disk?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Test Monitoring Coverage").font(.title2.bold())
            Text("A test reads metadata once without saving or enabling monitoring. The helper can have different access after quit. A test never fills a gap in a past drop.")
            Picker("Folder", selection: $folder) {
                ForEach(TrackedFolder.presets, id: \.self) { Text($0.name).tag($0) }
            }.disabled(checking)
            Text(shortPath(subfolder ?? folder.location(in: workspace.maintenance.home))).lineLimit(2).truncationMode(.middle).textSelection(.enabled)
            if folder == .downloads || folder == .movies {
                HStack {
                    Button("Choose Smaller Folder…") { chooseSubfolder() }
                    if subfolder != nil {
                        Button("Use Full Preset") { subfolder = nil; reset() }
                    }
                }.disabled(checking)
                Text("After a successful test, you can choose one subfolder instead of all of \(folder.name).")
            }
            Text("Up to 50,000 entries and four seconds. Folder totals are for inspection only.").foregroundStyle(.secondary)
            if let result { Text(result).fontWeight(.medium) }
            if let test, subfolder != nil {
                if let inbox = metrics.health.inbox, inbox.keepDiskHistory, approved {
                    if inbox.measuredFolders.contains(test.folder) {
                        Text("Already selected for measurements after quit.")
                    } else if inbox.measuredFolders.count == AlertInbox.folderLimit && inbox.measurement(in: folder) == nil {
                        Text("Turn off one measured folder in Alert Inbox to make room.")
                    } else {
                        Button("Monitor This Folder…") { confirming = true }
                            .disabled(workspace.locked || checking)
                    }
                } else {
                    Text("Monitoring requires an approved helper, rapid disk warnings and seven-day disk history in Alert Inbox.")
                }
            }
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
        }.padding(22).frame(width: 500).fixedSize(horizontal: false, vertical: true)
        .alert("Measure this folder after quit?", isPresented: $confirming, presenting: test) { test in
            Button("Cancel", role: .cancel) {}
            Button("Allow Monitoring") { monitor(test) }
        } message: { test in
            let old = metrics.health.inbox?.measurement(in: folder)
            let change = old.map { "Replaces \($0.name) and clears its saved measurements. " } ?? ""
            Text("\(test.folder.name)\n\n\(change)The helper saves the relative folder path and directory identities locally until turned off. It retains times and totals for seven days. A new baseline starts at the next complete check. Other folders and alerts stay in place.")
        }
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
                try inbox.checkCoverage(folder, home: home, ignoring: rules, subfolder: subfolder)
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
            case .success(let tested):
                test = tested
                result = "Complete in this app · \(bytes(tested.bytes)) allocated"
                approved = workspace.maintenance.helper.mode == .enabled && BackgroundProtectionView.registrationState() == .approved
            case .failure(let error): issue = error as? SpaceInventory.CoverageIssue ?? .inaccessible
            }
        }
    }

    private func monitor(_ tested: AlertInbox.CoverageTest) {
        let health = metrics.health
        let helper = workspace.maintenance.helper
        health.loadInbox(helper)
        defer { workspace.maintenance.helperStatus = helper.status }
        do {
            guard !workspace.locked, helper.mode == .enabled, var next = health.inbox,
                  workspace.ignored == IgnoreList(defaults: .standard) else { throw CocoaError(.fileWriteNoPermission) }
            try next.monitor(tested, home: workspace.maintenance.home, ignoring: workspace.ignored, confirmed: true,
                             approved: BackgroundProtectionView.registrationState() == .approved)
            health.saveInbox(next)
            guard health.inbox == next, health.inboxProblem == nil else { throw CocoaError(.fileWriteUnknown) }
            dismiss()
        } catch {
            reset()
            result = "Couldn’t save monitoring. Check helper approval and folder settings, then retry within five minutes of a fresh test."
        }
    }

    private func chooseSubfolder() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.resolvesAliases = false
        panel.directoryURL = subfolder ?? folder.location(in: workspace.maintenance.home)
        panel.message = "Choose a local subfolder of \(folder.name). Monitoring requires a separate confirmation."
        if panel.runModal() == .OK, let selected = panel.url {
            subfolder = selected
            reset()
        }
    }

    private func reset() {
        test = nil
        confirming = false
        result = nil
        disk = nil
        issue = nil
    }
}
