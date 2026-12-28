import CoveCore
import SwiftUI

struct AlertInboxView: View {
    let metrics: Metrics
    @Environment(Workspace.self) private var workspace
    @Environment(\.scenePhase) private var phase
    @State private var confirming = false
    @State private var approved = false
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
                if let inbox = health.inbox {
                    controls(inbox)
                    if inbox.entries.isEmpty {
                        Text("No alerts recorded yet. Check Monitoring coverage to see what was checked.")
                            .foregroundStyle(.secondary)
                    }
                    ForEach(inbox.entries) { entry in row(entry, now: health.checked ?? .now) }
                } else {
                    Text("Turn this on to collect scheduled update alerts while TidyBeacon runs, plus storage, thermal, integrity, ClamAV and coverage alerts from the app and any enabled helper. This doesn’t enable scans or register a helper.")
                }
            }.font(.callout).padding(1)
        }
        .task(id: phase) {
            refresh()
            if phase == .active { await health.verifyPermission() }
        }
        .alert("Turn off and clear Alert Inbox?", isPresented: $confirming) {
            Button("Cancel", role: .cancel) {}
            Button("Turn Off and Clear", role: .destructive) { health.saveInbox(nil) }
        } message: {
            Text("Clears these summaries and stops notifications after quit. Monitoring, regular app notifications, original findings and quarantine stay unchanged.")
        }
    }

    private func refresh() {
        let helper = maintenance.helper
        maintenance.helperStatus = helper.status
        health.loadInbox(helper)
        approved = helper.mode == .enabled && BackgroundProtectionView.registrationState() == .approved
    }

    private func controls(_ inbox: AlertInbox) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Toggle("Notify me after quitting TidyBeacon", isOn: Binding(get: { health.inbox?.afterQuit == true }, set: {
                if $0 { refresh() }
                guard var next = health.inbox, !$0 || (approved && health.notifications) else { return }
                next.afterQuit = $0
                health.saveInbox(next)
            })).toggleStyle(.switch).disabled(!inbox.afterQuit && (!approved || !health.notifications))
            Text("While signed in, the optional helper can send a generic notice after a check, usually every 15 minutes. Alerts are grouped, at most once per category per hour. Checks can be delayed.")
                .foregroundStyle(.secondary)
            if !approved {
                Text("After-quit delivery is inactive. Check Protection after quit and Login Items.")
            }
            if !health.notifications {
                Text("Enable macOS notifications in Health to receive alerts.")
            } else if health.paused {
                Text("Notifications paused until \(health.pausedUntil.formatted()).")
            }
            if inbox.deliveryFailed {
                Label("Background delivery was unavailable. Check notification permissions and helper registration.", systemImage: "bell.slash")
                    .foregroundStyle(.orange)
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

    private func row(_ entry: AlertInbox.Entry, now: Date) -> some View {
        let urgent = [.storage, .thermal, .malware].contains(entry.kind)
        let title: String = switch entry.kind {
        case .storage: "Below your free-space target"
        case .thermal: "High thermal pressure"
        case .malware: "ClamAV flagged files · Review before opening"
        case .integrity: "App or helper changed · Signature check only"
        case .coverage: "Protection check incomplete"
        case .updates: "Scheduled update check · Review offers or gaps"
        }
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(title).font(.headline)
                Spacer()
                if entry.acknowledged { Text("Acknowledged") }
                else if !entry.active { Text("No longer observed") }
                else if let until = entry.snoozedUntil, until > now { Text("Snoozed until \(until.formatted())") }
                else { Text(urgent ? "High priority" : "Review").foregroundStyle(urgent ? Color.red : Color.orange) }
            }
            Text("\(entry.fromHelper ? "Background helper" : "TidyBeacon") · \(entry.date.formatted(date: .abbreviated, time: .standard))")
                .foregroundStyle(.secondary)
            HStack {
                switch entry.kind {
                case .storage:
                    Button("Refresh Storage") { metrics.refresh(); workspace.monitorTab = .storage }
                case .thermal:
                    Button("Live Readings") { workspace.monitorTab = .system }
                case .coverage, .malware:
                    Button("Review and Rescan…") { workspace.page = .malware }
                case .updates:
                    Button("Review App Updates…") { workspace.page = .updates }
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
