import SwiftUI
import CoveCore

struct IntegrityReview: View {
    let workspace: Workspace
    @State private var search = ""
    @State private var reviewOnly = false

    var body: some View {
        VStack(spacing: 14) {
            IntegrityMonitorPanel(workspace: workspace)
            manualCheck
        }
    }

    @ViewBuilder private var manualCheck: some View {
        if let report = workspace.integrityReport {
            VStack(alignment: .leading, spacing: 15) {
                let verified = report.rows.filter { $0.status == .verified }.count
                HStack {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("\(verified) of \(report.rows.count) signatures verified").font(.title2.bold())
                        Text("\(report.date.formatted()) · \(report.skipped) skipped").font(.callout).foregroundStyle(.secondary)
                    }
                    Spacer()
                    InventoryButton(coverage: report.inventory)
                    Button { workspace.verifySignatures() } label: { Label("Check Again", systemImage: "arrow.clockwise") }
                        .disabled(workspace.locked)
                }
                Text("Select an app for signing details. A signature check can flag changed files. It can’t tell you whether an app is free of malware.")
                    .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 14) {
                    TextField("Search apps, bundle IDs or signers", text: $search)
                    Toggle("Needs review (\(report.rows.count - verified))", isOn: $reviewOnly)
                }
                let rows = report.rows.filter { row in
                    (!reviewOnly || row.status != .verified) && (search.isEmpty ||
                        [row.app.name, row.app.bundleID, row.signer, row.teamID].compactMap { $0 }
                            .contains { $0.localizedCaseInsensitiveContains(search) })
                }
                if rows.isEmpty {
                    ContentUnavailableView(report.rows.isEmpty ? "No supported applications" : "No matching signatures",
                        systemImage: "checkmark.shield", description: Text("Checks cover readable third-party apps in both Applications folders and one level of vendor folders."))
                } else {
                    ScrollView {
                        LazyVStack(spacing: 0) {
                            ForEach(rows) { row in
                                SignatureLine(workspace: workspace, row: row)
                                Divider()
                            }
                        }.padding(.horizontal, 16)
                    }.panel()
                }
            }
            .onAppear { if workspace.reviewTool == .integrity { reviewOnly = true } }
        } else {
            VStack(spacing: 16) {
                ScanEmblem(symbol: "checkmark.shield")
                    .accessibilityHidden(true)
                Text("Check installed app signatures").font(.title.bold())
                Text("Use macOS to check third-party apps for damaged signatures or modified files. The check runs locally without opening the apps. Large apps can take a few minutes.")
                    .font(.system(size: 14)).lineSpacing(4).multilineTextAlignment(.center)
                    .foregroundStyle(.secondary).frame(maxWidth: 440)
                Button("Check Signatures") { workspace.verifySignatures() }
                    .buttonStyle(BeaconButton()).controlSize(.large).disabled(workspace.locked)
                Label("This check doesn’t scan for malware.", systemImage: "info.circle")
                    .foregroundStyle(.secondary).font(.callout)
            }.frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}

private struct IntegrityMonitorPanel: View {
    let workspace: Workspace
    @State private var showing = false
    @State private var forgetting = false
    private var monitor: Maintenance { workspace.maintenance }
    private var history: IntegrityHistory { monitor.integrityHistory }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Toggle("Monitor app integrity", isOn: Binding(get: { monitor.monitorIntegrity }, set: {
                    monitor.setIntegrity($0, workspace: workspace)
                })).toggleStyle(.switch).controlSize(.small).font(.headline)
                Spacer()
                if monitor.monitorIntegrity {
                    if monitor.checkingIntegrity {
                        ProgressView().controlSize(.small)
                        Text("Checking…")
                    } else {
                        Button("Refresh Monitor") { monitor.pollIntegrity(workspace, force: true) }
                            .disabled(!monitor.canRefreshIntegrity)
                    }
                }
                Button("History (\(history.notices.count))…") { showing = true }
            }
            Text("Watch eligible apps for signature and helper changes while TidyBeacon runs. Works offline without ClamAV. This doesn’t detect malware or change apps.")
                .fixedSize(horizontal: false, vertical: true).foregroundStyle(.secondary)
            if monitor.monitorIntegrity, history.date == nil, !monitor.checkingIntegrity, monitor.integrityProblem == nil {
                Text("Waiting for other work to finish before the first check.").foregroundStyle(.secondary)
            }
            if monitor.monitorIntegrity, let date = history.date {
                Text("Last review · \(date.formatted()) · Signatures checked · \(history.checked) · Gaps · \(history.unavailable)")
                    .foregroundStyle(history.unavailable > 0 ? Color.orange : .secondary)
            }
            if let problem = monitor.integrityProblem { Text(problem).foregroundStyle(.orange) }
            if monitor.monitorIntegrity && monitor.integrityEventsUnavailable {
                Text("File events unavailable. Periodic checks may miss changes.").foregroundStyle(.orange)
            }
            if monitor.monitorIntegrity && history.incompleteHelpers {
                Text("Incomplete helper coverage. Review Background Items for details.").foregroundStyle(.orange)
            }
        }.font(.callout).padding(14).panel(12).disabled(workspace.locked)
        .sheet(isPresented: $showing) { historySheet }
    }

    private var historySheet: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("App Integrity History").font(.title2.bold())
                Spacer()
                Button("Done") { showing = false }.keyboardShortcut(.cancelAction)
            }
            Text("The first check records a comparison and flags invalid signatures. File events trigger checks while idle. Inventory is reviewed every 15 minutes and full checks run on launch and daily. Updates and moves can explain changes. Confirm unexpected results with the publisher.")
            Text("TidyBeacon keeps app fingerprints, signing details and the latest 60 changes on this Mac. Turning monitoring off keeps this history. Alerts follow Health notification settings.")
                .foregroundStyle(.secondary)
            if let date = history.fullCheck {
                Text("Last full pass · \(date.formatted())").font(.headline)
            }
            if history.notices.isEmpty {
                ContentUnavailableView("No changes recorded", systemImage: "clock")
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 10) {
                        ForEach(history.notices) { notice in
                            HStack {
                                Text(verbatim: notice.app).font(.headline).lineLimit(1)
                                Spacer()
                                Text(notice.date.formatted()).foregroundStyle(.secondary)
                            }
                            Text(verbatim: notice.detail).textSelection(.enabled)
                            Divider()
                        }
                    }
                }
            }
            HStack {
                Button("Forget History…", role: .destructive) { forgetting = true }
                    .disabled(monitor.checkingIntegrity || (history.date == nil && monitor.integrityProblem == nil))
                Spacer()
                Button("Background Items") {
                    showing = false
                    workspace.page = .startup
                }
            }
        }.font(.callout).padding(22).frame(width: 560, height: 490)
        .alert("Stop monitoring and forget history?", isPresented: $forgetting) {
            Button("Cancel", role: .cancel) {}
            Button("Forget History", role: .destructive) { monitor.forgetIntegrity(workspace: workspace) }
        } message: { Text("This clears the saved comparison and integrity alerts. Your apps stay in place.") }
    }
}

private struct SignatureLine: View {
    let workspace: Workspace
    let row: IntegrityRow
    @State private var expanded = false

    private var title: String {
        switch row.status {
        case .verified: "Verified"
        case .unsigned: "Unsigned"
        case .invalid: "Invalid signature"
        case .untrusted: "Unverified signer"
        case .adHoc: "Ad hoc"
        case .unavailable: "Check unavailable"
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 12) {
                Button { expanded.toggle() } label: {
                    HStack(spacing: 12) {
                        AppTitle(app: row.app)
                        Spacer()
                        Label(title, systemImage: row.status == .verified ? "checkmark.seal" :
                            row.status == .invalid ? "exclamationmark.triangle" : "info.circle")
                            .accessibilityLabel(title)
                            .foregroundStyle(row.status == .verified ? Color.teal : row.status == .invalid ? .orange : .secondary)
                            .fixedSize()
                        Image(systemName: expanded ? "chevron.up" : "chevron.down").font(.caption).foregroundStyle(.secondary)
                    }.contentShape(Rectangle())
                }.buttonStyle(.plain).accessibilityValue(expanded ? "Expanded" : "Collapsed")
                RevealButton(url: row.id)
            }
            if expanded {
                VStack(alignment: .leading, spacing: 8) {
                    Text(row.detail).fixedSize(horizontal: false, vertical: true)
                    if let signer = row.signer { Text("Signer · \(signer)").textSelection(.enabled) }
                    if let team = row.teamID { Text("Team ID · \(team)").textSelection(.enabled) }
                    Text(shortPath(row.id)).textSelection(.enabled).foregroundStyle(.secondary)
                    Button("Review App Privacy") {
                        workspace.privacySearch = row.app.bundleID
                        workspace.page = .privacy
                    }
                }.padding(.leading, 51).padding(.bottom, 4)
            }
        }.padding(.vertical, 13)
    }
}
