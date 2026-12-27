import SwiftUI
import CoveCore

private func versionCount(_ count: Int) -> String {
    count == 1 ? "1 possible update" : "\(count) possible updates"
}

private enum UpdateFilter: String, CaseIterable {
    case all = "All apps", available = "Available", eligible = "In-app updates"
    case manual = "Manual updates", unchecked = "Unchecked", incompatible = "Incompatible"

    func includes(_ row: UpdateRow) -> Bool {
        switch self {
        case .all: true
        case .available: row.available
        case .eligible: row.upgrade != nil
        case .manual: row.available && row.upgrade == nil
        case .unchecked: !row.checked && !row.incompatible
        case .incompatible: row.incompatible
        }
    }
}

struct AppUpdates: View {
    @Bindable var workspace: Workspace
    @State private var query = ""
    @State private var filter = UpdateFilter.all
    @State private var showSources = false
    @State private var details: UpdateRow?
    @State private var selection = Set<URL>()
    private var maintenance: Maintenance { workspace.maintenance }
    private var extraSources: Int { [workspace.includeStore, workspace.includePublishers, workspace.includeBrew].filter { $0 }.count }

    var body: some View {
        VStack(alignment: .leading, spacing: 13) {
            HStack {
                if let report = workspace.visibleUpdates {
                    let checked = report.rows.filter(\.checked).count
                    VStack(alignment: .leading, spacing: 4) {
                        let count = report.rows.filter(\.available).count
                        Text(checked == 0 ? "No versions compared" : versionCount(count)).font(.title2.bold())
                        Text("\(checked) of \(report.rows.count) versions compared · \(report.date.formatted(date: .abbreviated, time: .shortened))")
                            .font(.callout).foregroundStyle(.secondary)
                    }
                } else {
                    Text("Check installed versions").font(.title2.bold())
                }
                Spacer()
                Button("App Store ↗") { openStore() }
                Button { showSources.toggle() } label: {
                    Label(extraSources == 0 ? "Sources" : "Sources (+\(extraSources))", systemImage: "slider.horizontal.3")
                }
                .popover(isPresented: $showSources) {
                    VStack(alignment: .leading, spacing: 12) {
                        HStack {
                            Text("Update sources").font(.title2.bold())
                            Spacer()
                            Button("Done") { showSources = false }.keyboardShortcut(.defaultAction)
                        }
                        Text("TidyBeacon compares versions with the public Homebrew catalog. Choose additional sources for your next manual check.")
                            .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        Divider()
                        ManualUpdateSources(workspace: workspace)
                        if workspace.visibleUpdates == nil { ignoredMenu }
                    }.padding(20).frame(width: 410)
                }
                Button(workspace.updates == nil ? "Check for Updates" : "Check Again") {
                    workspace.checkUpdates()
                }.buttonStyle(.borderedProminent).controlSize(.large).disabled(workspace.locked)
            }

            SystemUpdateCheck(workspace: workspace)
            VersionSchedule(workspace: workspace)
            if let report = workspace.visibleUpdates {
                if !report.warnings.isEmpty {
                    UpdateWarnings(warnings: report.warnings)
                }
                results(report)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 18) {
                        detail("arrow.down.circle", "Compare locally by default",
                               "TidyBeacon downloads the public Homebrew catalog and matches versions on this Mac. It sends no app identifiers for this comparison.")
                        detail("macwindow", "Expand your coverage",
                               "Open Sources to check purchases with Apple and supported releases with publishers, including selected Sparkle feeds. Review available updates and release notes before opening the official update channel.")
                        if workspace.brew.available {
                            detail("shippingbox", "Review one or more updates",
                                   "Enable Homebrew in Sources to update eligible apps here. Other apps update through the App Store or their own updater.")
                        }
                    }.padding(20).frame(maxWidth: .infinity, alignment: .leading).panel()
                }
            }
        }.onChange(of: workspace.updates?.date) {
            details = nil
            selection.removeAll()
        }.sheet(item: $details) { row in
            UpdateDetails(row: row, applications: workspace.applications)
        }
    }

    @ViewBuilder private var ignoredMenu: some View {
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
            (query.isEmpty || $0.app.name.localizedCaseInsensitiveContains(query)) && filter.includes($0)
        }
        let eligible = matches.compactMap(\.upgrade)
        let selected = eligible.filter { selection.contains($0.appURL) }
        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                TextField("Search apps", text: $query)
                Picker("Show", selection: $filter) {
                    ForEach(UpdateFilter.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }.fixedSize()
                ignoredMenu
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
                        Button(query.isEmpty && filter == .all ? "Update All Eligible…" : "Update All Shown…") { review(eligible) }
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
                                    Text(version(row)).font(.callout)
                                        .foregroundStyle(row.incompatible ? Color.orange : row.available ? Color.ocean : .secondary)
                                        .lineLimit(1).truncationMode(.middle).help(version(row))
                                }
                                Spacer()
                                Button { details = row } label: { Image(systemName: "info.circle") }
                                    .buttonStyle(.borderless).help("Version details, release notes and local verification")
                                    .accessibilityLabel("Update details for \(row.app.name)")
                                action(row)
                                Menu {
                                    Button("Version Details…") { details = row }
                                    if let notes = row.releaseNotes { Link("Release Notes ↗", destination: notes) }
                                    Button("Show in Finder") { reveal(row.id) }
                                    Divider()
                                    Button("Ignore Updates for \(row.app.name)") {
                                        maintenance.ignoredUpdates.insert(row.app.bundleID.lowercased())
                                        selection.formIntersection(workspace.visibleUpdates?.rows.map(\.id) ?? [])
                                        workspace.selectedUpgrades.formIntersection(workspace.eligibleUpgrades.map(\.id))
                                    }.disabled(workspace.locked)
                                } label: { Image(systemName: "ellipsis.circle") }
                                    .menuIndicator(.hidden).fixedSize().accessibilityLabel("Options for \(row.app.name)")
                            }.padding(.vertical, 11).help(shortPath(row.id))
                            Divider()
                        }
                    }.padding(.horizontal, 16)
                }.panel()
            }
            Text("Open ⓘ for release notes and to verify a version after updating. Only eligible Homebrew apps can update here.")
                .font(.callout).foregroundStyle(.secondary)
        }.onChange(of: query) { selection.removeAll() }
        .onChange(of: filter) { selection.removeAll() }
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
        if let release = row.release {
            if row.incompatible, let minimum = release.minimumSystem {
                return "\(current) → \(release.version) · Requires macOS \(minimum)"
            }
            if row.available { return "\(current) → \(release.version) · \(release.source)" }
            return "\(current) · \(row.checked ? "No newer version" : "Not compared") · \(release.source)"
        }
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
        } else if row.incompatible {
            Button("Requirements…") { details = row }
        } else if let release = row.release {
            Link(release.source == "App Store" ? "App Store ↗" : "Publisher ↗", destination: release.destination)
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
            Text("Scheduled checks use only the public catalog while TidyBeacon is open. They never install updates.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if let problem = settings.versionProblem {
                Label(problem, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
            }
            if let check, workspace.page == .assistant || settings.pendingVersions != nil {
                let count = check.excluding(settings.ignoredUpdates).rows.filter(\.available).count
                HStack {
                    Text("\(check.catalogFailed && count == 0 ? "Catalog unavailable" : versionCount(count)) · \(check.date.formatted(date: .abbreviated, time: .shortened))")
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
