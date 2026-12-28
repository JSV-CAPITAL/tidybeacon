import CoveCore
import ServiceManagement
import SwiftUI

struct BackgroundProtectionView: View {
    let maintenance: Maintenance
    @Environment(\.scenePhase) private var phase
    @State private var state = HelperRegistration.State.unregistered
    @State private var mode = BackgroundProtection.Mode.off
    @State private var confirming = false
    @State private var changing = false
    @State private var issue: String?

    private static let agent = SMAppService.agent(plistName: HelperRegistration.label + ".plist")
    private static func registrationState() -> HelperRegistration.State {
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
        if mode == .paused { return "Paused" }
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
            Text("Optional helper · Every 15 minutes while TidyBeacon is closed. Checks free space, temperature warnings and the protection options you enable. Review results here when you return.")
                .foregroundStyle(.secondary)
            if state == .unknown {
                Text("macOS reports no service record. You can request registration here. Checks require approval.")
                    .foregroundStyle(.secondary)
            } else if state == .missing {
                Text("The packaged helper couldn’t be verified. Use a complete copy of TidyBeacon.").foregroundStyle(.orange)
            }
            if let last = maintenance.helperStatus { summary(last) }
            if let issue { Text(issue).foregroundStyle(.orange) }
            HStack {
                if mode == .enabled && (state == .approved || state == .pending) {
                    Button("Pause Helper") { apply { try control.pause() } }
                } else if state != .missing {
                    Button(mode == .paused ? "Resume Helper…" : "Enable Helper…") { confirming = true }
                }
                if mode != .off || state == .approved || state == .pending {
                    Button("Disable Helper") { apply { try await control.disable() } }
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
        .alert("Allow checks after quitting TidyBeacon?", isPresented: $confirming) {
            Button("Cancel", role: .cancel) {}
            Button("Allow Helper") { apply { try control.enable(confirmed: true) } }
        } message: {
            Text("Register a background item with macOS for this account. It checks disk space and thermal warnings, plus any enabled App Integrity checks, watched folders, apps and scheduled Quick Scans. Malware scanning requires ClamAV. It keeps a local summary, never deletes or quarantines files and can be disabled here. macOS may require approval in Login Items.")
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
        if last.incomplete {
            Text(last.engineUnavailable ? "Incomplete check. Verify ClamAV and its signatures." :
                    "Incomplete check. See Monitoring coverage for pending batches or checks needing attention.").foregroundStyle(.orange)
        }
        if last.integrityChanges > 0, let date = last.lastIntegrityChange {
            Text("\(last.integrityChanges) integrity changes on \(date.formatted()). Review App Integrity. Signature changes alone don’t indicate malware.").foregroundStyle(.orange)
        }
        if last.flagged > 0, let date = last.lastFlaggedAt {
            Text("ClamAV flagged \(last.flagged) on \(date.formatted()). Run a fresh scan of your monitored locations to locate files.").foregroundStyle(.orange)
        }
        if last.flagged > 0 || last.integrityChanges > 0 {
            Button("Acknowledge Helper Alerts") { apply { try maintenance.helper.acknowledge() } }
                .disabled(changing)
        }
    }

    private func refresh() {
        state = Self.registrationState()
        mode = maintenance.helper.mode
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
