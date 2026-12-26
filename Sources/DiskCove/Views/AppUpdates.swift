import SwiftUI
import CoveCore

private func versionCount(_ count: Int) -> String {
    count == 1 ? "1 possible update" : "\(count) possible updates"
}

struct AppUpdates: View {
    @Bindable var workspace: Workspace
    @State private var query = ""
    @State private var availableOnly = false
    @State private var selection = Set<URL>()
    private var maintenance: Maintenance { workspace.maintenance }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                if let report = workspace.visibleUpdates {
                    let checked = report.rows.filter(\.checked).count
                    VStack(alignment: .leading, spacing: 4) {
                        let count = report.rows.filter(\.available).count
                        Text(report.catalogFailed && checked == 0 ? "Catalog unavailable" : versionCount(count)).font(.title2.bold())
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

            VersionSchedule(workspace: workspace)
            HStack {
                if workspace.brew.available {
                    Toggle("Check Homebrew for in-app updates", isOn: $workspace.includeBrew)
                        .help("Runs brew in manual version checks here and in Smart Scan this session. Homebrew may request package metadata online.")
                        .disabled(workspace.locked)
                }
                Spacer()
                if !maintenance.ignoredUpdates.isEmpty {
                    Menu("Ignored (\(maintenance.ignoredUpdates.count))") {
                        ForEach(maintenance.ignoredUpdates.sorted(), id: \.self) { id in
                            Button("Show \(id)") { maintenance.ignoredUpdates.remove(id) }
                        }
                        Divider()
                        Button("Show All") { maintenance.ignoredUpdates.removeAll() }
                    }.fixedSize().disabled(workspace.locked)
                }
            }
            if let report = workspace.visibleUpdates {
                if !report.warnings.isEmpty {
                    Label(report.warnings.joined(separator: " "), systemImage: "exclamationmark.triangle")
                        .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                results(report)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 18) {
                        detail("arrow.down.circle", "Compare locally",
                               "Download Homebrew’s public version catalog on demand. DiskCove matches apps on this Mac without sending your app list.")
                        detail("macwindow", "Check with the publisher",
                               "For direct downloads, use the app’s own updater or visit its publisher. Versions can vary by Mac and release channel. Check App Store purchases separately.")
                        if workspace.brew.available {
                            detail("shippingbox", "Review one or more updates",
                                   "Enable Homebrew to run brew during manual version checks here and in Smart Scan. Homebrew may request package metadata online.")
                        }
                    }.padding(20).frame(maxWidth: .infinity, alignment: .leading).panel()
                }
            }
        }.onChange(of: workspace.updates?.date) { selection.removeAll() }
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
        let eligible = matches.compactMap(\.upgrade)
        let selected = eligible.filter { selection.contains($0.appURL) }
        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 16) {
                TextField("Search apps", text: $query)
                Toggle("Possible updates only", isOn: $availableOnly)
            }
            if !eligible.isEmpty {
                HStack {
                    Text("\(eligible.count) eligible · Homebrew").font(.headline)
                    Spacer()
                    if !selected.isEmpty {
                        Button("Clear") { selection.removeAll() }
                        Button("Update Selected (\(selected.count))…") { review(selected) }
                            .buttonStyle(.borderedProminent)
                    } else {
                        Button(query.isEmpty ? "Update All Eligible…" : "Update All Shown…") { review(eligible) }
                            .buttonStyle(.borderedProminent)
                    }
                }.disabled(workspace.locked)
            } else if workspace.includeBrew {
                Text("No eligible upgrades shown. Use Check Again to verify Homebrew packages.")
                    .font(.callout).foregroundStyle(.secondary)
            }
            if matches.isEmpty {
                let empty = workspace.updates?.rows.isEmpty == true ? "No supported apps found" : "All apps ignored"
                ContentUnavailableView(report.rows.isEmpty ? empty : "No results for this filter",
                    systemImage: "magnifyingglass", description: Text("Only readable apps in Applications and ~/Applications are listed."))
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(matches.sorted { $0.available && !$1.available }) { row in
                            HStack(spacing: 12) {
                                if row.upgrade != nil {
                                    Toggle("Select \(row.app.name)", isOn: Binding(get: { selection.contains(row.id) },
                                        set: { if $0 { selection.insert(row.id) } else { selection.remove(row.id) } }))
                                        .labelsHidden().disabled(workspace.locked)
                                }
                                Image(nsImage: NSWorkspace.shared.icon(forFile: row.id.path))
                                    .resizable().frame(width: 36, height: 36).accessibilityHidden(true)
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(row.app.name).font(.headline).lineLimit(1)
                                    Text(version(row)).font(.callout).foregroundStyle(row.available ? Color.ocean : .secondary)
                                        .lineLimit(1).truncationMode(.middle).help(version(row))
                                }
                                Spacer()
                                action(row)
                                Menu {
                                    if let notes = row.releaseNotes { Link("Release Notes ↗", destination: notes) }
                                    Button("Show in Finder") { reveal(row.id) }
                                    Divider()
                                    Button("Ignore Updates for \(row.app.name)") {
                                        selection.remove(row.id)
                                        maintenance.ignoredUpdates.insert(row.app.bundleID.lowercased())
                                    }.disabled(workspace.locked)
                                } label: { Image(systemName: "ellipsis.circle") }
                                    .menuIndicator(.hidden).fixedSize().accessibilityLabel("Options for \(row.app.name)")
                            }.padding(.vertical, 11).help(shortPath(row.id))
                            Divider()
                        }
                    }.padding(.horizontal, 16)
                }.panel()
            }
            Text("Use the app’s own updater for direct downloads. Open an app’s menu for available release notes or to ignore it.")
                .font(.callout).foregroundStyle(.secondary)
        }.onChange(of: query) { selection.removeAll() }
    }

    private func review(_ items: [BrewUpdate]) {
        guard let queue = UpdateQueue(items) else {
            workspace.error = "Multiple copies match the same app. Review each copy separately."
            return
        }
        workspace.toolRequest = ToolRequest(action: .upgrade(queue))
    }

    private func version(_ row: UpdateRow) -> String {
        if let update = row.upgrade { return "\(update.installed) → \(update.latest) · Homebrew" }
        let current = row.app.version.isEmpty ? "Version unknown" : row.app.version
        switch row.catalog?.status {
        case .newer: return "\(current) → \(row.catalog?.latest ?? "") · Catalog"
        case .noNewer: return "\(current) · No newer version listed"
        case .appStore: return "\(current) · App Store purchase"
        default: return row.app.declaresSparkle ? "\(current) · Check in app (Sparkle)" : "\(current) · Not compared"
        }
    }

    @ViewBuilder private func action(_ row: UpdateRow) -> some View {
        if let update = row.upgrade {
            Button("Review Update…") { review([update]) }
                .disabled(workspace.locked)
        } else if row.catalog?.status == .appStore {
            Button("App Store ↗") { openStore() }
        } else if row.available, let match = row.catalog, let url = match.publisherURL ?? match.releaseURL {
            Link(match.publisherURL == nil ? "Release Info ↗" : "Publisher ↗", destination: url)
        } else if row.app.declaresSparkle {
            Button("Show App") { reveal(row.id) }.help("Open the app in Finder and choose Check for Updates in its app menu.")
        }
    }

    private func openStore() {
        if !NSWorkspace.shared.open(URL(string: "macappstore://showUpdatesPage")!) {
            workspace.error = "Open the App Store and choose Updates in the sidebar."
        }
    }
}

struct VersionSchedule: View {
    let workspace: Workspace

    var body: some View {
        @Bindable var settings = workspace.maintenance
        let check = settings.pendingVersions ?? workspace.updates
        return VStack(alignment: .leading, spacing: 6) {
            HStack {
                Picker("Online version checks", selection: $settings.updateSchedule) {
                    ForEach(Cadence.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }.fixedSize().disabled(workspace.locked)
                Spacer()
                if settings.checkingVersions {
                    ProgressView().controlSize(.small)
                    Button("Cancel Check") { settings.interrupt() }
                } else if let next = settings.nextUpdate {
                    Text("Next · \(next.formatted(date: .abbreviated, time: .shortened))")
                        .font(.callout).foregroundStyle(.secondary)
                }
            }
            Text("While open, DiskCove can download the public catalog on a schedule. It never installs automatically.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if let problem = settings.versionProblem {
                Label(problem, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
            }
            if let check, workspace.page == .assistant || settings.pendingVersions != nil {
                let count = check.excluding(settings.ignoredUpdates).rows.filter(\.available).count
                HStack {
                    Text("\(check.catalogFailed ? "Catalog unavailable" : versionCount(count)) · \(check.date.formatted(date: .abbreviated, time: .shortened))")
                    Spacer()
                    Button(settings.pendingVersions == nil ? "App Updates" : "Review Latest Check") {
                        workspace.updates = check
                        settings.pendingVersions = nil
                        workspace.page = .updates
                    }.disabled(workspace.locked)
                }
            }
        }
    }
}
