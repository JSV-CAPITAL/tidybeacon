import CoveCore
import ServiceManagement
import SwiftUI

struct HelperAlertReview: View {
    let workspace: Workspace
    let status: BackgroundProtection.Status
    private var maintenance: Maintenance { workspace.maintenance }
    private var busy: Bool { workspace.locked || maintenance.coverageBusy }

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            Label("Helper alerts", systemImage: "shield").font(.headline)
            Text("Review checks all eligible files in this location again. Confirmed means ClamAV flagged items during the recheck. Resolved means a complete recheck found none. No file is removed automatically.")
                .foregroundStyle(.secondary)
            ForEach(status.reviews) { alert in
                Divider()
                row(alert)
            }
            if status.hasUnassignedAlerts {
                Text("Earlier findings have no saved location. Review enabled locations in Monitoring coverage.")
                    .foregroundStyle(.orange)
            }
            if status.integrityChanges > 0 {
                HStack {
                    Text("App Integrity · \(status.integrityChanges) changes. A changed signature alone does not establish malware.")
                    Spacer()
                    if maintenance.monitorIntegrity {
                        Button("Review Integrity") {
                            workspace.page = .integrity
                            maintenance.rescan(.integrity, workspace: workspace)
                        }.disabled(busy || !maintenance.canRefreshIntegrity)
                    }
                }
            }
            if status.flagged > 0 || status.integrityChanges > 0 {
                Divider()
                Text("Acknowledging dismisses these alerts. It does not resolve them or affect findings in this session.")
                    .foregroundStyle(.secondary)
                Button("Acknowledge Helper Alerts") {
                    do { try maintenance.helper.acknowledge() }
                    catch { workspace.error = "Couldn’t acknowledge alerts. Refresh helper status and try again." }
                    maintenance.helperStatus = maintenance.helper.status
                }.disabled(busy)
            }
        }.font(.callout).fixedSize(horizontal: false, vertical: true).padding(14).panel()
    }

    private func row(_ alert: BackgroundProtection.Alert) -> some View {
        let target = alert.target
        let title = maintenance.coverageTitle(target)
        let enabled = maintenance.coverageTargets.contains(target)
        let pending = maintenance.manualBatches[target] != nil
        return HStack {
            VStack(alignment: .leading, spacing: 3) {
                Text(verbatim: title).fontWeight(.medium).lineLimit(1).truncationMode(.middle).help(title)
                Text("\(alert.state.rawValue) · \(alert.count) flagged on \(alert.date.formatted())")
                    .foregroundStyle(alert.outstanding ? Color.orange : Color.secondary)
                if alert.state != .resolved {
                    if !enabled { Text("Monitoring stopped for this location.").foregroundStyle(.secondary) }
                    else if !maintenance.protection.ready { Text("Check ClamAV and its signatures to review.").foregroundStyle(.orange) }
                    else if pending { Text("Partial recheck · More batches remain.").foregroundStyle(.secondary) }
                }
            }
            Spacer()
            if enabled, alert.state != .resolved {
                Button(pending ? "Continue" : "Review Now") { maintenance.rescan(target, workspace: workspace) }
                    .disabled(busy || !maintenance.protection.ready)
                    .accessibilityLabel(pending ? "Continue review of \(title)" : "Review \(title) now")
            }
        }
    }
}

struct HelperCompatibility: View {
    let status: BackgroundProtection.Status?

    var body: some View {
        if let status, status.compatible, (0...1800).contains(Date.now.timeIntervalSince(status.date)) {
            Text("Compatible helper reported at \(status.date.formatted()).").foregroundStyle(.secondary)
        } else {
            VStack(alignment: .leading, spacing: 3) {
                if let status, !status.awaitingReport {
                    Text(status.compatible ? "Last helper report is stale." : "Last report came from a different helper version.")
                } else {
                    Text("Waiting for a compatible helper check.")
                }
                Text("Checks run only while the app is closed. If a report is missing after 30 minutes awake and signed in, check Login Items. For an older helper, use Repair Registration in Protection after quit.")
            }.foregroundStyle(.orange)
        }
    }
}

struct BackgroundProtectionView: View {
    let maintenance: Maintenance
    @Environment(\.scenePhase) private var phase
    @State private var state = HelperRegistration.State.unregistered
    @State private var mode = BackgroundProtection.Mode.off
    @State private var confirming = false
    @State private var disabling = false
    @State private var repairing = false
    @State private var confirmRefresh = false
    @State private var confirmStartup = false
    @State private var schedule: SignatureRefresh?
    @State private var changing = false
    @State private var issue: String?

    private static let agent = SMAppService.agent(plistName: HelperRegistration.label + ".plist")
    static func registrationState() -> HelperRegistration.State {
        guard HelperRegistration.bundled(in: Bundle.main.bundleURL) else { return .missing }
        return switch agent.status {
        case .enabled: .approved
        case .requiresApproval: .pending
        case .notRegistered: .unregistered
        case .notFound: .unknown
        @unknown default: .missing
        }
    }

    private var control: HelperRegistration {
        HelperRegistration(helper: maintenance.helper, state: Self.registrationState,
                           register: { try Self.agent.register() }, unregister: { try await Self.agent.unregister() })
    }

    private var title: String {
        if mode == .off {
            if state == .pending || state == .approved { return "Off · Still registered" }
            return state == .missing ? "Off · Helper unavailable" : "Off"
        }
        if mode == .paused { return state == .pending ? "Paused · Approve in Login Items, then resume" : "Paused" }
        switch state {
        case .pending: return "Waiting for macOS approval"
        case .approved: return "Enabled"
        case .missing, .unknown, .unregistered: return "Inactive · Check registration"
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label("Protection after quit", systemImage: "shield.lefthalf.filled").font(.headline)
                Spacer()
                Text(title).foregroundStyle(.secondary)
            }
            Text("Optional helper · About every 15 minutes while TidyBeacon is closed. Checks free space, temperature warnings and the protection options you enable. Choose disk loss warnings and notifications separately in System Monitor → Alert Inbox.")
                .foregroundStyle(.secondary)
            if mode == .enabled && state == .approved {
                HelperCompatibility(status: maintenance.helperStatus)
            }
            if state == .unknown {
                Text("macOS reports no service record. You can request registration here. Checks require approval.")
                    .foregroundStyle(.secondary)
            } else if state == .missing {
                Text("The packaged helper couldn’t be verified. Use a complete copy of TidyBeacon.").foregroundStyle(.orange)
            }
            if let startup = maintenance.startupMonitor {
                Toggle("Check launch jobs after quit", isOn: Binding(get: { startup.afterQuit }, set: { on in
                    if on { confirmStartup = true }
                    else { apply { try control.monitorStartupAfterQuit(false, confirmed: true) } }
                })).disabled(changing || (!startup.afterQuit && (state != .approved || mode != .enabled)))
                if startup.afterQuit && (state != .approved || mode != .enabled) {
                    Text("Launch checks after quit are inactive. Verify helper approval and status.").foregroundStyle(.orange)
                }
            }
            if state == .approved && mode == .enabled || schedule != nil { signatureControl }
            if let last = maintenance.helperStatus { summary(last) }
            if let issue { Text(issue).foregroundStyle(.orange) }
            if mode != .off && state != .missing {
                Button("Repair Registration…") { repairing = true }.disabled(changing)
            }
            HStack {
                if mode == .enabled && (state == .approved || state == .pending) {
                    Button("Pause Helper") { apply { try control.pause() } }
                } else if state != .missing && (mode == .off || state == .approved) {
                    Button(mode == .paused ? "Resume Helper…" : "Enable Helper…") { confirming = true }
                }
                if mode != .off || state == .approved || state == .pending {
                    Button("Disable Helper…") { disabling = true }
                }
                if state == .pending || issue != nil {
                    Button("Open Login Items…") { SMAppService.openSystemSettingsLoginItems() }
                }
                Spacer()
                Button("Refresh Status") { refresh() }
            }.disabled(changing)
        }
        .font(.callout).fixedSize(horizontal: false, vertical: true)
        .padding(14).panel()
        .onAppear { refresh() }
        .onChange(of: phase) { if phase == .active { refresh() } }
        .alert("Check launch jobs after quit?", isPresented: $confirmStartup) {
            Button("Cancel", role: .cancel) {}
            Button("Allow Launch Checks") { apply { try control.monitorStartupAfterQuit(true, confirmed: true) } }
        } message: {
            Text("The approved helper can compare launch settings and executable identities while TidyBeacon is closed. It uses the same local fingerprints as Background Items. No service will be changed.")
        }
        .alert("Refresh signatures after quit?", isPresented: $confirmRefresh) {
            Button("Cancel", role: .cancel) {}
            Button("Allow Signature Updates") {
                apply {
                    guard canRefresh else { throw CocoaError(.featureUnsupported) }
                    try control.allowSignatureRefresh(confirmed: true)
                }
            }
        } message: {
            Text("While TidyBeacon is closed, the approved helper can run the installed freshclam updater to contact ClamAV and download definitions to this Mac. Updates run about every 12 hours with backoff after failures. Files stay on this Mac. No software is installed and no files are quarantined.")
        }
        .alert("Repair helper registration?", isPresented: $repairing) {
            Button("Cancel", role: .cancel) {}
            Button("Repair Registration") { apply { try await control.repair(confirmed: true) } }
        } message: {
            Text("Pause checks, remove the old registration if present, and register the helper from this copy. Keeps compatible alerts, history, checkpoints and settings. Enabled checks resume only with immediate approval. If approval is pending, approve in Login Items and resume here. Verify a new report after closing TidyBeacon.")
        }
        .alert("Disable the helper?", isPresented: $disabling) {
            Button("Cancel", role: .cancel) {}
            Button("Disable Helper", role: .destructive) { apply { try await control.disable() } }
        } message: {
            Text("Stops after-quit checks, signature updates and notifications. Launch checks while open keep their own setting. Clears background disk-loss history and checkpoints. Alert summaries stay in place.")
        }
        .alert("Allow checks after quitting TidyBeacon?", isPresented: $confirming) {
            Button("Cancel", role: .cancel) {}
            Button("Allow Helper") { apply { try control.enable(confirmed: true) } }
        } message: {
            Text("Register a background item with macOS for this account. It checks disk space and thermal warnings, plus any enabled App Integrity checks, watched folders, apps and scheduled Quick Scans. Malware scanning requires ClamAV. It keeps a local summary, never deletes or quarantines files and can be disabled here. macOS may require approval in Login Items.")
        }
    }

    private var canRefresh: Bool {
        mode == .enabled && state == .approved && maintenance.protection.installed &&
            maintenance.protection.canUpdate && maintenance.coverageTargets.contains { $0 != .integrity }
    }

    @ViewBuilder
    private var signatureControl: some View {
        Toggle("Refresh signatures after quit", isOn: Binding(get: { schedule != nil }, set: { enabled in
            if enabled { confirmRefresh = true }
            else { apply { try control.stopSignatureRefresh() } }
        })).disabled(changing || (schedule == nil && !canRefresh))
        if !canRefresh {
            Text("Requires an enabled, approved helper, ClamAV with freshclam and a watched location or scheduled Quick Scan.")
                .foregroundStyle(.secondary)
        } else if let schedule {
            let current = maintenance.protection.refresh
            let retry = (current.lastAttempt ?? .distantPast) > (schedule.lastAttempt ?? .distantPast)
                ? current.retryAfter : schedule.retryAfter
            if let retry {
                Text("Automatic retry eligible from \(retry.formatted()).").foregroundStyle(.secondary)
            } else {
                Text("Checks for updates about every 12 hours, counting refreshes while open. Sleep or delayed checks can leave gaps.")
                    .foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder
    private func summary(_ last: BackgroundProtection.Status) -> some View {
        Text("Last attempt · \(last.date.formatted())").fontWeight(.medium)
        if let free = last.freeBytes {
            Text("\(bytes(free)) free · \(last.watchCount) watches · \(last.checkedFiles) files checked by ClamAV")
            if last.lowSpace { Text("Low free space at the last check.").foregroundStyle(.orange) }
            if last.thermalWarning { Text("High thermal pressure at the last check.").foregroundStyle(.orange) }
        }
        if let date = last.lastIntegrityCheck, let count = last.integrityChecked {
            Text("App Integrity · \(count) checked on \(date.formatted())")
        }
        if let date = last.lastQuickScan { Text("Last Quick Scan · \(date.formatted())") }
        if let warning = last.signatureIssue { Text(warning.message).foregroundStyle(.orange) }
        if last.incomplete {
            Text(last.engineUnavailable ? "Incomplete check. Verify ClamAV and its signatures." :
                    "Incomplete check. See Monitoring coverage for pending batches or checks needing attention.").foregroundStyle(.orange)
        }
    }

    private func refresh() {
        state = Self.registrationState()
        mode = maintenance.helper.mode
        maintenance.loadStartup()
        schedule = maintenance.helper.signatureRefresh
        maintenance.protection.mergeRefresh(schedule)
        maintenance.helperStatus = maintenance.helper.status
    }

    private func apply(_ action: @escaping @MainActor () async throws -> Void) {
        guard !changing else { return }
        changing = true
        issue = nil
        Task {
            do { try await action() }
            catch { issue = "Couldn’t complete this change. Check Login Items and folder access. \(error.localizedDescription)" }
            refresh()
            changing = false
        }
    }
}
