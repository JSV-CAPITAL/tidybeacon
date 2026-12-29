import SwiftUI
import CoveCore

struct ScanOptions: View {
    @Bindable var workspace: Workspace
    var title = "Scan Options"
    @State private var open = false

    var body: some View {
        return Button { open = true } label: { Label(title, systemImage: "slider.horizontal.3") }
            .sheet(isPresented: $open) {
                VStack(alignment: .leading, spacing: 16) {
                    HStack {
                        Text("Smart Scan options").font(.title2.bold())
                        Spacer()
                        Button("Done") { open = false }.keyboardShortcut(.defaultAction)
                    }
                    Picker("Options", selection: $locations) {
                        Text("Checks").tag(0)
                        Text("File locations").tag(1)
                        Text("Optional checks").tag(2)
                    }.pickerStyle(.segmented).labelsHidden()
                    ScrollView {
                        if locations == 0 { standard }
                        else if locations == 1 { ScanFolders(workspace: workspace) }
                        else { checks }
                    }
                    Divider()
                    Text("Settings stay on this Mac. Changes apply to future scans.")
                        .font(.callout).foregroundStyle(.secondary)
                }.padding(22).frame(width: 482, height: 515)
            }
    }

    @State private var locations = 0

    private var standard: some View {
        let maintenance = workspace.maintenance
        return VStack(alignment: .leading, spacing: 10) {
            Text("Quick Scan uses the marked local checks. Deep and scheduled scans also use the remaining enabled checks within their allowed locations.")
                .foregroundStyle(.secondary)
            ForEach(CareCategory.allCases) { category in
                Text(category.rawValue).font(.headline)
                ForEach(CareTool.allCases.filter { $0.category == category && CareOptions.standard.contains($0) }, id: \.self) { tool in
                    HStack {
                        Toggle(tool.rawValue, isOn: Binding(get: { !maintenance.skippedChecks.contains(tool) },
                            set: { enabled in
                                if enabled { maintenance.skippedChecks.remove(tool) }
                                else { maintenance.skippedChecks.insert(tool) }
                            }))
                        Spacer()
                        if CareOptions.quick.enabledChecks.contains(tool) {
                            Label("Quick", systemImage: "bolt").font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
            }
            if CareOptions.quick.enabledChecks.isSubset(of: maintenance.skippedChecks) {
                Text("Quick Scan needs at least one enabled Quick check.").foregroundStyle(.orange)
            }
            Text("Startup checks and enabled helpers share a list. File checks share one folder inventory. Each runs only the analyses you choose.")
                .font(.callout).foregroundStyle(.secondary)
            Button("Restore standard checks") { maintenance.skippedChecks = [] }.disabled(maintenance.skippedChecks.isEmpty)
        }.frame(maxWidth: .infinity, alignment: .leading).fixedSize(horizontal: false, vertical: true).padding(2)
    }

    private var checks: some View {
        @Bindable var maintenance = workspace.maintenance
        return VStack(alignment: .leading, spacing: 12) {
            Toggle("Check installed app signatures", isOn: $maintenance.signatures)
            Text("This local check can take several minutes. It doesn’t detect malware.")
                .foregroundStyle(.secondary)
            Divider()
            Text("Manual scans only").font(.headline)
            Toggle("Include Advanced Cleanup", isOn: $maintenance.deep)
            Text("Review old package caches, app data and diagnostics. Incomplete installers are checked only when Downloads is selected.").foregroundStyle(.secondary)
            Toggle("Measure Trash on this Mac and connected drives", isOn: $maintenance.trash)
            Text("macOS may request access. Deletion always requires separate review.").foregroundStyle(.secondary)
            Toggle("Include ClamAV Quick Scan", isOn: $maintenance.malware)
            Text("Quick Scan checks Downloads and LaunchAgents independently of File locations. Set up ClamAV in Malware Scan first.").foregroundStyle(.secondary)
            Toggle("Include Mail downloads", isOn: $maintenance.mail)
            Text("macOS may request access to local attachments. Quit Mail before scanning.")
                .foregroundStyle(.secondary)
            Toggle("Check for app updates online", isOn: $maintenance.updates)
            Text("Matches the public Homebrew catalog locally.")
                .foregroundStyle(.secondary)
            if maintenance.updates { ManualUpdateSources(workspace: workspace) }
        }.frame(maxWidth: .infinity, alignment: .leading).fixedSize(horizontal: false, vertical: true).padding(2)
    }
}

struct AssistantView: View {
    let workspace: Workspace
    let metrics: Metrics
    private var maintenance: Maintenance { workspace.maintenance }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                nextSteps
                HStack {
                    Label("Cleanup Planner", systemImage: "target").font(.headline)
                    Spacer()
                    ScanHistoryButton(maintenance: maintenance)
                    Button("Plan Cleanup…") { workspace.settingGoal = true }.disabled(workspace.locked)
                }
                schedule
                HStack {
                    Text("Recommendations").font(.title2.bold())
                    Spacer()
                    Button("Storage History") { workspace.monitorTab = .storage; workspace.page = .monitor }
                    Button("Advanced Cleanup") { workspace.page = .advanced }
                }
                if let alert = metrics.trends.rapid?.estimate ?? metrics.trends.alert {
                    alertRow(alert, tab: .storage)
                }
                if let advice = metrics.health.processAdvice { alertRow(advice, tab: .apps) }
                if workspace.protectionWarning {
                    HStack {
                        Label(workspace.protectionStatus, systemImage: "exclamationmark.shield")
                            .foregroundStyle(.orange)
                        Spacer()
                        Button("Review Malware Scan") { workspace.page = .malware }
                    }.padding(14).panel(12)
                }
                healthAlerts
                if let report = workspace.care {
                    Button("Scan Coverage") {
                        workspace.showingCoverage = true
                        workspace.showResults(.overview)
                    }.disabled(workspace.locked)
                    let checks = workspace.checks(for: report).filter {
                        $0.id != .updates && ($0.id != .malware || workspace.detections.isEmpty) && ($0.count > 0 || $0.status == .partial || $0.status == .unavailable)
                    }
                    if checks.isEmpty {
                        Label(report.options.isQuick ? "No other findings in Quick Scan." : "No other findings from the enabled checks.", systemImage: "checkmark.circle")
                    } else {
                        Text("From \(report.options.isQuick ? "Quick Scan" : "Smart Scan") · \(report.date.formatted()). Storage estimates can overlap. Open a review to decide what to keep.")
                            .font(.callout).foregroundStyle(.secondary)
                        ForEach(checks) { check in CheckRow(workspace: workspace, check: check) }
                    }
                } else if maintenance.pending == nil {
                    Text("Run Smart Scan for recommendations about files, apps and startup items. Detailed findings stay in memory until you quit or make changes.")
                        .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }.padding(1)
        }
    }

    private var healthAlerts: some View {
        ForEach(HealthSignal.allCases.filter { metrics.health.active[$0] != nil }, id: \.self) { signal in
            let tab: MonitorTab = switch signal {
            case .storage: .storage
            case .cpu, .memory: .apps
            case .thermal: .health
            }
            alertRow(signal.rawValue, tab: tab)
        }
    }

    private func alertRow(_ title: String, tab: MonitorTab) -> some View {
        HStack {
            Label(title, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
            Spacer()
            Button("View \(tab.rawValue)") { workspace.monitorTab = tab; workspace.page = .monitor }
        }.padding(14).panel(12)
    }

    private var nextSteps: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 12) {
                TileIcon(page: .assistant)
                VStack(alignment: .leading, spacing: 4) {
                    Text(maintenance.reminderDue ? "Your checkup is due" : "Mac checkup").font(.title2.bold())
                    Text(maintenance.lastScan.map { "Last scan · \($0.formatted())" } ?? "No completed checkups yet")
                        .foregroundStyle(.secondary)
                }
                Spacer()
                ScanOptions(workspace: workspace)
                Button("Run Smart Scan") { workspace.startSmartScan() }
                    .buttonStyle(.borderedProminent).disabled(workspace.locked)
            }
            if let amount = maintenance.trashWaiting {
                HStack {
                    Label("\(bytes(amount)) in Trash from past cleanups at last check", systemImage: "trash")
                    Spacer()
                    Button("Review") { workspace.page = .activity; workspace.showingRecovery = true }
                        .disabled(workspace.locked)
                }
            }
            if maintenance.reminderDue {
                Button("Dismiss until next reminder") { maintenance.dismissReminder() }.buttonStyle(.link)
            }
            if let report = maintenance.pending {
                Divider()
                HStack {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Background results ready · \(report.date.formatted())").font(.headline)
                        Text(report.isPartial ? "Some checks were skipped. No files changed." : "No files changed.")
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    if workspace.selectedTaskCount > 0 {
                        Button("Finish Current Selection") { workspace.showResults(.overview) }
                    } else {
                        Button("Review Results") { maintenance.review(in: workspace) }
                            .buttonStyle(.borderedProminent).disabled(workspace.locked)
                    }
                }
            }
        }.padding(16).panel()
    }

    private var schedule: some View {
        @Bindable var settings = maintenance
        return VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("Maintenance", systemImage: "calendar").font(.headline)
                Spacer()
                if maintenance.running {
                    ProgressView().controlSize(.small)
                    Button("Cancel Background Scan") { maintenance.interrupt() }
                } else {
                    Button("Scan in Background") { maintenance.run(workspace: workspace, metrics: metrics) }
                        .disabled(workspace.locked || maintenance.checkingVersions)
                }
            }
            Text("Local checks run while TidyBeacon is open. Background scans skip Mail and online updates. They never remove files or quit apps.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Divider()
            HStack(alignment: .top, spacing: 18) {
                cadence("Background scan", $settings.schedule, date: maintenance.nextScan)
                cadence("Checkup reminder", $settings.reminders, date: maintenance.nextReminder)
            }
            if let problem = maintenance.problem {
                Label(problem, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
            }
            Divider()
            Toggle("Remind me about past cleanups in Trash", isOn: $settings.trashReminders)
            Text("Checks saved receipts for items still in Trash after a day. At 1 GB or more, Assistant shows a reminder. Optional notifications are limited to once a week. macOS may ask for access.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Divider()
            VersionSchedule(workspace: workspace)
            Divider()
            HStack {
                Text(metrics.health.notifications ? "Notifications enabled" : "Reminders appear in TidyBeacon.")
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Notification Settings") { workspace.monitorTab = .health; workspace.page = .monitor }
            }
        }.padding(16).panel()
    }

    private func cadence(_ title: String, _ choice: Binding<Cadence>, date: Date?) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Picker(title, selection: choice) {
                ForEach(Cadence.allCases, id: \.self) { value in Text(value.rawValue).tag(value) }
            }
            if let date {
                Text(date <= Date.now ? "Due now" : "Next · \(date.formatted(date: .abbreviated, time: .shortened))")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }.frame(maxWidth: .infinity, alignment: .leading)
    }
}
