import Combine
import ServiceManagement
import SwiftUI
import CoveCore

struct Uninstaller: View {
    let workspace: Workspace
    @State private var selected = [InstalledApp]()
    @State private var marked = Set<URL>()
    @State private var search = ""
    @State private var revision = 0
    @State private var order = AppTriage.Order.name
    @State private var inactiveOnly = false
    @State private var copiesOnly = false
    @State private var measured = AppTriage.Order.name
    @State private var running = Set<String>()

    var body: some View {
        let measure: AppTriage.Order = order == .footprint || measured == .footprint ? .footprint :
            (order == .largest ? .largest : measured)
        VStack(alignment: .leading, spacing: 16) {
            if selected.isEmpty {
                HStack {
                    Text("Applications").font(.title2.bold())
                    Spacer()
                    TextField("Search name or bundle ID", text: $search)
                        .textFieldStyle(.roundedBorder).frame(width: 220)
                    Button { marked.removeAll(); measured = .name; revision += 1 } label: { Label("Refresh", systemImage: "arrow.clockwise") }
                }
                HStack {
                    Picker("Sort by", selection: $order) {
                        ForEach(AppTriage.Order.allCases, id: \.self) { Text($0.rawValue) }
                    }.fixedSize()
                    Spacer()
                    Toggle("Copies only", isOn: $copiesOnly)
                    Toggle("Last used 90+ days ago", isOn: $inactiveOnly)
                }
                Text(hint).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            Inspection(title: measure == .footprint ? "Measuring apps and their Library data…" :
                        measure == .largest ? "Measuring app bundles…" : "Reading installed applications…",
                       load: { [apps = workspace.applications, ignored = workspace.ignored, brew = workspace.brew] in
                try apps.manager(measuring: measure, ignoring: ignored, brew: brew)
            }) { result in
                if !selected.isEmpty {
                    Button { selected = [] } label: {
                        Label("All Applications", systemImage: "chevron.left")
                    }.keyboardShortcut("[", modifiers: .command)
                    Inspection(title: "Checking app files and ownership…", load: {
                        [apps = workspace.applications, ignored = workspace.ignored, selected] in
                        try selected.map { try apps.managerReview($0, ignoring: ignored) }
                    }) { reviews in
                        AppReview(workspace: workspace, apps: reviews, inventory: result)
                    }
                } else {
                    inventory(result, showSizes: measure != .name).onAppear { measured = measure }
                }
            }.id(measure).id(revision)
        }
        .onAppear { if workspace.reviewTool == .unused { inactiveOnly = true } }
        .onChange(of: workspace.removals.pending.map(\.app.url)) { previous, current in
            let removed = Set(current).subtracting(previous)
            guard !removed.isEmpty else { return }
            marked.subtract(removed)
            if selected.contains(where: { removed.contains($0.url) }) {
                selected.removeAll()
                workspace.error = "An app in this review moved to Trash. Review the remaining selection again."
            }
            if selected.isEmpty { revision += 1 }
        }
        .onReceive(NSWorkspace.shared.publisher(for: \.runningApplications)) { apps in
            let identifiers = Set(apps.compactMap(\.bundleIdentifier))
            if running != identifiers { running = identifiers }
        }
    }

    private var hint: String {
        if copiesOnly { return "Copies share a bundle ID. Versions are compared on this Mac. Review each location before uninstalling." }
        if inactiveOnly { return "Based on Spotlight records. Running apps and apps with unknown dates are excluded." }
        if order == .footprint { return "Includes identifiable Library data, even when shared or protected. Open an app to check what can move to Trash." }
        return "Choose Total footprint to include Library data. Open an app to inspect it or check several to uninstall together."
    }

    @ViewBuilder private func inventory(_ result: AppTriage, showSizes: Bool) -> some View {
        let visible = result.matching(search, order: order, inactiveOnly: inactiveOnly, running: running, copiesOnly: copiesOnly)
        let footprint = order == .footprint
        if visible.isEmpty {
            ContentUnavailableView(result.apps.isEmpty ? "No supported applications" : "No matching apps",
                systemImage: "square.grid.2x2", description: Text(result.apps.isEmpty
                    ? "Checked /Applications and ~/Applications, including one level of ordinary subfolders."
                    : "Try another search or clear the filters."))
        } else {
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(visible) { app in
                        HStack(spacing: 0) {
                            Toggle("Select \(app.name) for uninstall", isOn: Binding(
                                get: { marked.contains(app.url) },
                                set: { if $0 { marked.insert(app.url) } else { marked.remove(app.url) } }
                            )).labelsHidden().toggleStyle(.checkbox).padding(.leading, 14)
                                .disabled(app.blocked != nil || workspace.ignored.overlaps(app.url))
                            Button { selected = [app] } label: {
                                HStack(spacing: 14) {
                                    AppTitle(app: app, detail: result.caption(for: app))
                                    Spacer()
                                    if workspace.ignored.overlaps(app.url) {
                                        Text("Ignored").foregroundStyle(.secondary)
                                    } else {
                                        if app.blocked != nil {
                                            Image(systemName: "lock").accessibilityLabel("Restricted")
                                        }
                                        VStack(alignment: .trailing, spacing: 3) {
                                            if showSizes {
                                                Text((footprint ? result.footprints : result.sizes)[app.url].map(bytes)
                                                     ?? (footprint ? "Incomplete" : "Size unknown"))
                                                    .monospacedDigit().fontWeight(.medium)
                                            }
                                            SwiftUI.Group {
                                                if running.contains(app.bundleID) { Text("Running") }
                                                else if let date = result.lastUsed[app.url] {
                                                    Text("Last used \(date.formatted(date: .abbreviated, time: .omitted))")
                                                } else { Text("Last use unknown") }
                                            }.font(.callout).foregroundStyle(.secondary)
                                        }.fixedSize()
                                    }
                                    Image(systemName: "chevron.right").foregroundStyle(.tertiary)
                                }.padding(.horizontal, 16).frame(minHeight: 74).contentShape(Rectangle())
                            }.buttonStyle(.plain)
                        }
                        Divider().padding(.leading, 65)
                    }
                }
            }.panel().clipShape(RoundedRectangle(cornerRadius: 16))
        }
        HStack {
            Text("\(visible.count.formatted()) shown  ·  \(result.skipped.formatted()) skipped")
            Spacer()
            if footprint {
                Text("\(visible.filter { result.footprints[$0.url] != nil }.count) footprints measured · Shared data can appear twice")
            } else if showSizes {
                let sizes = visible.compactMap { result.sizes[$0.url] }
                if let total = CleanupOutcome.total(sizes.map(Optional.some)) {
                    Text("\(bytes(total)) · \(sizes.count.formatted()) \(sizes.count == 1 ? "bundle measured" : "bundles measured")")
                }
            }
        }.font(.callout).foregroundStyle(.secondary)
        let picks = result.apps.filter { marked.contains($0.url) && $0.blocked == nil && !workspace.ignored.overlaps($0.url) }
        HStack {
            WatchToggle(watch: workspace.removals)
            Spacer()
            if !marked.isEmpty {
                Button("Clear") { marked.removeAll() }
            }
            Button("Review Uninstall (\(picks.count))") { selected = picks }
                .buttonStyle(.borderedProminent).disabled(picks.isEmpty || workspace.locked)
        }
    }
}

private extension AppTriage {
    func caption(for app: InstalledApp) -> String? {
        var parts = [String]()
        let count = copies(of: app).count
        if count > 1 {
            parts.append(older.contains(app.url) ? "Older copy" : "\(count) copies")
            parts.append(shortPath(app.url.deletingLastPathComponent()))
        }
        if let source = sources[app.url] { parts.append(source) }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }
}

struct AppTitle: View {
    let app: InstalledApp
    var detail: String? = nil
    var body: some View {
        Image(nsImage: NSWorkspace.shared.icon(forFile: app.url.path)).resizable().frame(width: 39, height: 39)
        VStack(alignment: .leading, spacing: 3) {
            HStack {
                Text(app.name).font(.headline)
                if !app.version.isEmpty { Text(app.version).foregroundStyle(.secondary) }
            }.lineLimit(1)
            Text(app.bundleID).font(.callout).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
            if let detail { Text(detail).font(.callout).foregroundStyle(Color.ocean).lineLimit(1).truncationMode(.middle) }
        }.help(app.url.path)
    }
}

struct AppReview: View {
    let workspace: Workspace
    let apps: [InstalledApp]
    var inventory: AppTriage? = nil
    @State private var extras = Set<URL>()
    @State private var reset = false
    @State private var running = Set<String>()

    var body: some View {
        let removed = apps.first?.removed != nil
        let restricted = apps.count == 1 && apps.first?.blocked != nil
        let plan = AppPlan(apps, extras: extras, reset: reset)
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                if restricted {
                    Text("Application details").font(.title2.bold())
                } else if !removed && apps.count == 1 {
                    Picker("Action", selection: $reset) {
                        Text("Uninstall").tag(false)
                        Text("Reset App").tag(true)
                    }.pickerStyle(.segmented).labelsHidden().frame(width: 235)
                        .onChange(of: reset) { extras = [] }
                } else {
                    Text(removed ? "Files left after removal" : "Uninstall \(apps.count) apps")
                        .font(.title2.bold())
                }
                Spacer()
                if !restricted {
                    Text("\(extras.count) related \(extras.count == 1 ? "item" : "items") selected").foregroundStyle(.secondary)
                }
            }
            Text(reset
                ? "Keep the app. Choose caches or preferences to move to Trash. macOS may recreate settings."
                : "Optional files match the bundle ID. Measured footprints include protected data, which stays in place.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 14) {
                    ForEach(apps) { app in
                        section(app)
                    }
                }
            }
            if !restricted {
                HStack {
                    if let plan, let size = CleanupOutcome.total(plan.items.map(\.bytes)) {
                        Text("\(bytes(size)) to Trash").font(.headline)
                    } else if apps.contains(where: { $0.blocked != nil }) {
                        Text("Return to the list and deselect restricted apps.").foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button(removed ? "Review Leftovers…" : reset ? "Review Reset…" : "Review Uninstall…") {
                        guard let plan else { return }
                        if apps.count == 1, !reset, !removed, let app = apps.first {
                            workspace.toolRequest = ToolRequest(action: .uninstall(app, extras))
                        } else {
                            workspace.toolRequest = ToolRequest(action: .manageApps(plan))
                        }
                    }.buttonStyle(.borderedProminent).controlSize(.large)
                        .disabled(workspace.locked || plan == nil || apps.contains { running.contains($0.bundleID) })
                }
            }
        }
        .onReceive(NSWorkspace.shared.publisher(for: \.runningApplications)) { apps in
            running = Set(apps.compactMap(\.bundleIdentifier))
        }
    }

    private func section(_ app: InstalledApp) -> some View {
        let choices = reset ? app.resettable : app.extras
        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 12) {
                AppTitle(app: app)
                Spacer()
                VStack(alignment: .trailing, spacing: 2) {
                    if let size = app.footprint {
                        Text("\(bytes(size)) measured").font(.headline)
                    }
                    else if app.bytes != nil {
                        Text("Partial footprint").foregroundStyle(.secondary)
                    }
                    if let size = app.bytes {
                        Text("\(bytes(size)) app").foregroundStyle(.secondary)
                    }
                }.fixedSize()
                if app.removed == nil && !workspace.ignored.overlaps(app.url) {
                    IgnoreButton(workspace: workspace, url: app.url)
                    RevealButton(url: app.url)
                }
            }
            Text(shortPath(app.removed?.url ?? app.url)).textSelection(.enabled)
                .foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
            if let inventory, apps.count == 1, !workspace.ignored.overlaps(app.url) {
                AppInformation(app: app, inventory: inventory, workspace: workspace)
            }
            if let blocked = app.blocked {
                Label(blocked, systemImage: "lock").foregroundStyle(.secondary)
            } else {
                if running.contains(app.bundleID) {
                    Label("Quit \(app.name) before continuing.", systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.orange)
                }
                if app.sharedData {
                    Label("Shared or unverified ownership. Related files are protected.", systemImage: "lock")
                        .foregroundStyle(.secondary)
                } else if choices.isEmpty {
                    Text("No eligible related files found.").foregroundStyle(.secondary)
                } else if let size = CleanupOutcome.total(choices.map(\.bytes)) {
                    Text("Optional related files · \(bytes(size))").font(.headline)
                }
                ForEach(choices) { item in
                    row(item, app: app, locked: false)
                }
            }
            if !app.protectedData.isEmpty {
                let total = CleanupOutcome.total(app.protectedData.map(\.bytes)).map(bytes) ?? "Incomplete"
                DisclosureGroup("Protected data · \(total)") {
                    ForEach(app.protectedData) { item in row(item, app: app, locked: true) }
                }
            }
        }.padding(14).panel()
    }

    private func row(_ item: ToolItem, app: InstalledApp, locked: Bool) -> some View {
        HStack(spacing: 10) {
            if locked {
                Image(systemName: "lock").accessibilityLabel("Protected")
            } else {
                Toggle("Select \(item.label)", isOn: Binding(
                    get: { extras.contains(item.url) },
                    set: { if $0 { extras.insert(item.url) } else { extras.remove(item.url) } }
                )).labelsHidden().toggleStyle(.checkbox)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(item.label).fontWeight(.medium)
                Text(shortPath(item.url)).font(.callout).foregroundStyle(.secondary)
                    .lineLimit(1).truncationMode(.middle).help(item.url.path)
            }
            Spacer()
            Text(item.bytes.map(bytes) ?? "Unknown").monospacedDigit().fixedSize()
            if !locked { IgnoreButton(workspace: workspace, url: item.url) }
            InsightButton(url: item.url) { .related(item, app: app, protected: locked) }
            RevealButton(url: item.url)
        }.padding(.vertical, 3)
    }
}

private struct AppInformation: View {
    let app: InstalledApp
    let inventory: AppTriage
    let workspace: Workspace
    @State private var expanded = false

    var body: some View {
        let copies = inventory.copies(of: app)
        HStack {
            Label(inventory.sources[app.url] ?? "Source unknown", systemImage: "shippingbox")
                .help("Based on local receipts. This does not verify the publisher.")
            Spacer()
            let date = inventory.lastUsed[app.url]?.formatted(date: .abbreviated, time: .omitted)
            Text(date.map { "Last used \($0)" } ?? "Last use unknown")
        }.font(.callout).foregroundStyle(.secondary)
        if let report = workspace.visibleUpdates, let update = report.rows.first(where: {
            $0.id == app.url && $0.app.bundleID == app.bundleID && $0.app.version == app.version && $0.available
        }), let version = update.offeredVersion {
            Button("Review update to \(version) in App Updates") { workspace.page = .updates }
                .buttonStyle(.link).disabled(workspace.locked)
                .help("From the update check on \(report.date.formatted(date: .abbreviated, time: .shortened))")
        }
        if copies.count > 1 {
            DisclosureGroup("\(copies.count) installations with this bundle ID") {
                ForEach(copies) { copy in
                    HStack {
                        Text(shortPath(copy.url)).lineLimit(1).truncationMode(.middle).help(copy.url.path)
                        Spacer()
                        if inventory.older.contains(copy.url) { Text("Older").foregroundStyle(.secondary) }
                        Text(copy.version.isEmpty ? "Unknown" : copy.version).lineLimit(1).monospacedDigit()
                        RevealButton(url: copy.url)
                    }
                }
            }
        }
        DisclosureGroup("Background helpers and extensions", isExpanded: $expanded) {
            if expanded {
                Inspection(title: "Looking for components…", load: {
                    [app, startup = workspace.startup, ignored = workspace.ignored] in
                    try AppComponents(app: app, startup: startup, ignoring: ignored)
                }) { report in
                    HStack {
                        Text(report.entries.isEmpty ? "No visible components found." : "Components may be inactive.")
                        Spacer()
                        Button("Login Items in Settings…") { SMAppService.openSystemSettingsLoginItems() }
                    }.font(.callout)
                    if report.partial {
                        Text("Some locations or launch settings couldn’t be verified.").foregroundStyle(.secondary)
                    }
                    ForEach(report.entries) { item in
                        HStack {
                            Text(item.url.lastPathComponent).lineLimit(1).truncationMode(.middle).help(item.url.path)
                            Spacer()
                            Text(item.kind).font(.callout).foregroundStyle(.secondary)
                            RevealButton(url: item.url)
                        }
                    }
                }
            }
        }
    }
}
