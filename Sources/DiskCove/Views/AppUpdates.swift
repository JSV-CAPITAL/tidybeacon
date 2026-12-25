import SwiftUI
import CoveCore

struct AppUpdates: View {
    @Bindable var workspace: Workspace
    @State private var query = ""
    @State private var availableOnly = false

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                if let report = workspace.updates {
                    let checked = report.rows.filter(\.checked).count
                    VStack(alignment: .leading, spacing: 4) {
                        let count = report.rows.filter(\.available).count
                        Text(count == 1 ? "1 possible update" : "\(count) possible updates").font(.title2.bold())
                        Text("\(checked) of \(report.rows.count) versions compared · \(report.date.formatted(date: .abbreviated, time: .shortened))")
                            .font(.callout).foregroundStyle(.secondary)
                    }
                } else {
                    Text("Check installed versions").font(.title2.bold())
                }
                Spacer()
                Button("App Store Updates ↗") { openStore() }
                Button(workspace.updates == nil ? "Check for Updates" : "Check Again") {
                    workspace.checkUpdates()
                }.buttonStyle(.borderedProminent).controlSize(.large).disabled(workspace.locked)
            }

            if workspace.brew.available {
                Toggle("Check Homebrew packages for in-app upgrades", isOn: $workspace.includeBrew)
                    .disabled(workspace.locked)
                    .onChange(of: workspace.includeBrew) { workspace.updates = nil }
            }
            if let report = workspace.updates {
                if !report.warnings.isEmpty {
                    Label(report.warnings.joined(separator: " "), systemImage: "exclamationmark.triangle")
                        .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                results(report)
            } else {
                VStack(alignment: .leading, spacing: 22) {
                    detail("arrow.down.circle", "Compare locally",
                           "Download Homebrew’s public version catalog on demand. DiskCove matches apps on this Mac without sending your app list.")
                    detail("macwindow", "Check with the publisher",
                           "For direct downloads, use the app’s own updater or visit its publisher. Versions can vary by Mac and release channel. Check App Store purchases separately.")
                    if workspace.brew.available {
                        detail("shippingbox", "Review each Homebrew upgrade",
                               "The optional Homebrew check runs brew to verify eligible packages and may contact Homebrew. Each upgrade requires your confirmation.")
                    }
                }.padding(24).frame(maxWidth: .infinity, alignment: .leading).panel()
                Spacer()
            }
        }
    }

    private func detail(_ icon: String, _ title: String, _ text: String) -> some View {
        HStack(alignment: .top, spacing: 16) {
            Image(systemName: icon).font(.title2).foregroundStyle(Color.ocean).frame(width: 24)
            VStack(alignment: .leading, spacing: 5) {
                Text(title).font(.headline)
                Text(text).foregroundStyle(.secondary).lineSpacing(2).fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func results(_ report: UpdateCheck) -> some View {
        let matches = report.rows.filter {
            (query.isEmpty || $0.app.name.localizedCaseInsensitiveContains(query)) && (!availableOnly || $0.available)
        }
        return VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 16) {
                TextField("Search apps", text: $query)
                Toggle("Possible updates only", isOn: $availableOnly)
            }
            if matches.isEmpty {
                ContentUnavailableView(report.rows.isEmpty ? "No supported apps found" : "No results for this filter",
                    systemImage: "magnifyingglass", description: Text("Only readable apps in Applications and ~/Applications are listed."))
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(matches.sorted { $0.available && !$1.available }) { row in
                            HStack(spacing: 12) {
                                Image(nsImage: NSWorkspace.shared.icon(forFile: row.id.path))
                                    .resizable().frame(width: 36, height: 36).accessibilityHidden(true)
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(row.app.name).font(.headline).lineLimit(1)
                                    Text(version(row)).font(.callout).foregroundStyle(row.available ? Color.ocean : .secondary)
                                        .lineLimit(1).truncationMode(.middle).help(version(row))
                                }
                                Spacer()
                                action(row)
                                RevealButton(url: row.id)
                            }.padding(.vertical, 11).help(shortPath(row.id))
                            Divider()
                        }
                    }.padding(.horizontal, 16)
                }.panel()
            }
            Text("For direct downloads, check availability in the app. A catalog match doesn’t guarantee compatibility.")
                .font(.callout).foregroundStyle(.secondary)
        }
    }

    private func version(_ row: UpdateRow) -> String {
        if let update = row.upgrade { return "\(update.installed) → \(update.latest) · Homebrew" }
        let current = row.app.version.isEmpty ? "Version unknown" : row.app.version
        switch row.catalog?.status {
        case .newer: return "\(current) → \(row.catalog?.latest ?? "") · Catalog"
        case .noNewer: return "\(current) · No newer version listed"
        case .appStore: return "\(current) · App Store purchase"
        default: return "\(current) · Not compared"
        }
    }

    @ViewBuilder private func action(_ row: UpdateRow) -> some View {
        if let update = row.upgrade {
            Button("Review Update…") { workspace.toolRequest = ToolRequest(action: .upgrade(update)) }
                .disabled(workspace.locked)
        } else if row.catalog?.status == .appStore {
            Button("App Store ↗") { openStore() }
        } else if row.available, let match = row.catalog, let url = match.publisherURL ?? match.releaseURL {
            Link(match.publisherURL == nil ? "Release Info ↗" : "Publisher ↗", destination: url)
        }
    }

    private func openStore() {
        if !NSWorkspace.shared.open(URL(string: "macappstore://showUpdatesPage")!) {
            workspace.error = "Open the App Store and choose Updates in the sidebar."
        }
    }
}
