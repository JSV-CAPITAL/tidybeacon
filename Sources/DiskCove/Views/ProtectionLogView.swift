import SwiftUI
import ServiceManagement
import CoveCore

struct LoginControl: View {
    @Environment(\.scenePhase) private var scenePhase
    @State private var status = SMAppService.mainApp.status
    @State private var changing = false
    @State private var issue: String?

    var body: some View {
        Toggle("Open TidyBeacon at login", isOn: Binding(get: {
            status == .enabled || status == .requiresApproval
        }, set: { enabled in
            guard !changing else { return }
            changing = true
            issue = nil
            Task {
                do {
                    if enabled { try SMAppService.mainApp.register() }
                    else { try await SMAppService.mainApp.unregister() }
                } catch {
                    issue = "Couldn’t change Login Items. Keep TidyBeacon in Applications and try again. \(error.localizedDescription)"
                }
                status = SMAppService.mainApp.status
                changing = false
            }
        }))
        .disabled(changing)
        .onChange(of: scenePhase) { if scenePhase == .active { status = SMAppService.mainApp.status } }
        if let issue { Text(issue).font(.callout).foregroundStyle(.orange) }
        if status == .requiresApproval || issue != nil {
            HStack {
                if status == .requiresApproval { Text("Waiting for macOS approval.").foregroundStyle(.orange) }
                Button("Open Login Items…") { SMAppService.openSystemSettingsLoginItems() }
            }
        }
    }
}

struct ProtectionLogView: View {
    let protection: Protection
    @Environment(\.dismiss) private var dismiss
    @State private var confirm = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("Protection History").font(.title2.bold())
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
            }
            Text("The last 60 scans, updates and quarantine actions stay on this Mac. This log contains no filenames or paths.")
                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if protection.history.events.isEmpty {
                ContentUnavailableView("No activity yet", systemImage: "clock.arrow.circlepath")
            } else {
                List(protection.history.events) { event in
                    HStack {
                        Image(systemName: event.failed || event.partial || event.flagged > 0 ? "exclamationmark.triangle" : "checkmark.circle")
                            .foregroundStyle(event.failed || event.partial || event.flagged > 0 ? Color.orange : Color.ocean)
                            .accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 4) {
                            Text(event.action.rawValue).font(.headline)
                            Text(event.summary).font(.callout)
                        }
                        Spacer()
                        Text(event.date.formatted()).foregroundStyle(.secondary).font(.callout)
                    }.padding(.vertical, 5)
                }.listStyle(.inset)
                Button("Clear History…") { confirm = true }
                    .alert("Clear protection history?", isPresented: $confirm) {
                        Button("Cancel", role: .cancel) {}
                        Button("Clear History", role: .destructive) { protection.history = ProtectionHistory() }
                    } message: {
                        Text("Quarantined files, recovery receipts and scan schedules will stay in place.")
                    }
            }
        }.padding(22).frame(width: 552, height: 465)
    }
}
