import SwiftUI
import CoveCore

struct IntegrityReview: View {
    let workspace: Workspace
    @State private var search = ""
    @State private var reviewOnly = false

    var body: some View {
        if let report = workspace.integrityReport {
            VStack(alignment: .leading, spacing: 15) {
                let verified = report.rows.filter { $0.status == .verified }.count
                HStack {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("\(verified) of \(report.rows.count) signatures verified").font(.title2.bold())
                        Text("\(report.date.formatted()) · \(report.skipped) skipped").font(.callout).foregroundStyle(.secondary)
                    }
                    Spacer()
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
                        systemImage: "checkmark.shield", description: Text("Only readable third-party apps directly in Applications and ~/Applications are checked."))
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
                Image(systemName: "checkmark.shield").font(.system(size: 40, weight: .medium))
                    .foregroundStyle(Color.ocean).frame(width: 88, height: 88)
                    .background(Color.ocean.opacity(0.10), in: RoundedRectangle(cornerRadius: 24))
                    .accessibilityHidden(true)
                Text("Check installed app signatures").font(.title.bold())
                Text("Use macOS to check third-party apps for damaged signatures or modified files. The check runs locally without opening the apps. Large apps can take a few minutes.")
                    .font(.system(size: 14)).lineSpacing(4).multilineTextAlignment(.center)
                    .foregroundStyle(.secondary).frame(maxWidth: 440)
                Button("Check Signatures") { workspace.verifySignatures() }
                    .buttonStyle(.borderedProminent).controlSize(.large).disabled(workspace.locked)
                Label("This check doesn’t scan for malware.", systemImage: "info.circle")
                    .foregroundStyle(.secondary).font(.callout)
            }.frame(maxWidth: .infinity, maxHeight: .infinity)
        }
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
