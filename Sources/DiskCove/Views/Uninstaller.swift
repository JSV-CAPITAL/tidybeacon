import Combine
import ServiceManagement
import SwiftUI
import CoveCore

struct ProtectedAppList: View {
    let apps: [ProtectedApp]

    var body: some View {
        if !apps.isEmpty {
            Text("Protected apps · Read-only").font(.headline)
            ForEach(apps) { app in
                VStack(alignment: .leading, spacing: 3) {
                    Text(shortPath(app.id)).textSelection(.enabled)
                    Text(app.reason).foregroundStyle(.secondary)
                }.fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

struct Uninstaller: View {
    let workspace: Workspace
    @State private var selected = [InstalledApp]()
    @State private var marked = Set<URL>()
    @State private var reviewVersion = 0
    @State private var search = ""
    @State private var revision = 0
    @State private var order = AppTriage.Order.name
    @State private var inactiveOnly = false
    @State private var copiesOnly = false
    @State private var outdatedOnly = false
    @State private var measured = AppTriage.Order.name
    @State private var running = Set<String>()
    @State private var report: AppTriage?
    @State private var scanning = true
    @State private var paused = false
    @State private var problem: String?

    private struct Request: Equatable {
        let measure: AppTriage.Order
        let revision: Int
        let paused: Bool
    }

    var body: some View {
        let request = Request(measure: measured, revision: revision, paused: paused)
        VStack(alignment: .leading, spacing: 12) {
            if selected.isEmpty {
                toolbar
                if let result = report {
                    dashboard(result)
                } else if let problem {
                    ContentUnavailableView("Couldn’t read applications", systemImage: "exclamationmark.triangle",
                                           description: Text(problem))
                } else if paused {
                    ContentUnavailableView("Scan paused", systemImage: "pause.circle", description: Text("Choose Refresh to try again."))
                } else {
                    ProgressView("Reading installed applications…").frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            } else if let result = report {
                Button { selected = [] } label: {
                    Label("All Applications", systemImage: "chevron.left")
                }.keyboardShortcut("[", modifiers: .command).tint(.ocean)
                Inspection(title: "Checking app files and ownership…", load: {
                    [apps = workspace.applications, ignored = workspace.ignored, selected] in
                    try apps.managerReviews(selected, ignoring: ignored)
                }) { reviews in
                    AppReview(workspace: workspace, apps: reviews, inventory: result) { reviewVersion += 1 }
                }.id(reviewVersion)
            }
        }
        .task(id: request) { await scan(request) }
        .onAppear { if workspace.reviewTool == .unused { inactiveOnly = true } }
        .onChange(of: workspace.ignored) { selected.removeAll(); refresh() }
        .onChange(of: order) {
            if order == .footprint || (order == .largest && measured == .name) {
                measured = order
                paused = false
            }
        }
        .onChange(of: workspace.removals.pending.map(\.app.url)) { previous, current in
            let removed = Set(current).subtracting(previous)
            guard !removed.isEmpty else { return }
            marked.subtract(removed)
            if selected.contains(where: { removed.contains($0.url) }) {
                selected.removeAll()
                workspace.error = "An app in this review moved to Trash. Review the remaining selection again."
            }
            if selected.isEmpty { refresh() }
        }
        .onReceive(NSWorkspace.shared.publisher(for: \.runningApplications)) { apps in
            let identifiers = Set(apps.compactMap(\.bundleIdentifier))
            if running != identifiers { running = identifiers }
        }
    }

    private func refresh() {
        marked.removeAll()
        report = nil
        paused = false
        revision += 1
    }

    private func scan(_ request: Request) async {
        guard !request.paused else { scanning = false; return }
        scanning = true
        problem = nil
        let apps = workspace.applications, ignored = workspace.ignored, brew = workspace.brew
        let refreshSizes = request.revision > 0 && report == nil
        let stream = AsyncThrowingStream<AppTriage, Error>(bufferingPolicy: .bufferingNewest(1)) { continuation in
            let job = Task.detached(priority: .userInitiated) {
                do {
                    let final = try apps.manager(measuring: request.measure, ignoring: ignored, brew: brew,
                                                 refresh: refreshSizes) { partial in
                        continuation.yield(partial)
                    }
                    continuation.yield(final)
                    continuation.finish()
                } catch { continuation.finish(throwing: error) }
            }
            continuation.onTermination = { _ in job.cancel() }
        }
        do {
            for try await result in stream {
                guard !Task.isCancelled else { return }
                if let old = report, !marked.isEmpty {
                    let keep = old.apps.filter { marked.contains($0.url) }.filter { app in
                        result.apps.contains { $0.sameInstallation(as: app) }
                    }
                    marked = Set(keep.map(\.url))
                }
                report = result
            }
        } catch {
            guard !Task.isCancelled else { return }
            problem = error.localizedDescription
        }
        if !Task.isCancelled { scanning = false }
    }

    private var toolbar: some View {
        HStack {
            TextField("Search name or bundle ID", text: $search)
                .textFieldStyle(.roundedBorder).frame(maxWidth: 240)
            Spacer()
            Picker("Sort by", selection: $order) {
                ForEach(AppTriage.Order.allCases, id: \.self) { Text($0.rawValue) }
            }.fixedSize()
            if scanning {
                Button("Stop") { paused = true }.tint(.ocean)
            } else {
                Button(action: refresh) { Label("Refresh", systemImage: "arrow.clockwise") }.tint(.ocean)
                    .help("Discard cached sizes and rescan applications.")
            }
        }
    }

    @ViewBuilder private func dashboard(_ result: AppTriage) -> some View {
        let check = workspace.visibleUpdates
        let updates = result.availableUpdates(in: check)
        let inactive = result.matching("", order: .name, inactiveOnly: true, running: running).count
        let copies = result.apps.filter { !result.copies(of: $0).isEmpty }.count
        HStack(spacing: 8) {
            Button("All (\(result.apps.count))") {
                inactiveOnly = false
                copiesOnly = false
                outdatedOnly = false
                search = ""
            }.tint(.ocean)
            Toggle("Unused 90d (\(inactive))", isOn: $inactiveOnly)
            Toggle("Copies (\(copies))", isOn: $copiesOnly)
            if check != nil {
                Toggle("Outdated (\(updates.count))", isOn: $outdatedOnly)
            } else {
                Button("Check Updates…") { workspace.page = .updates }
            }
            Spacer(minLength: 0)
        }.toggleStyle(.button).tint(.ocean)
        HStack {
            if scanning {
                ProgressView().controlSize(.small)
                Text(measured == .name ? "Reading app details…" : "Checking \(result.processed) of \(result.apps.count)…")
            } else if paused {
                Text("Stopped · Refresh to finish").foregroundStyle(.orange)
            } else if let problem {
                Text(problem).foregroundStyle(.orange)
            } else if result.cacheUnavailable {
                Text("Couldn’t save app sizes.").foregroundStyle(.orange)
            } else if let check {
                Text("Updates checked \(check.date.formatted(.relative(presentation: .named)))")
            } else {
                Text("Updates not checked")
            }
            Spacer()
            if check != nil {
                Button("Updates") { workspace.page = .updates }
            }
            Button("Leftovers") { workspace.page = .leftovers }
            Button("Installers") {
                workspace.showingInstallers = true
                if workspace.reports[.downloads] != nil { workspace.page = .downloads }
                else { workspace.start(.downloads) }
            }.help("Review installer files in Downloads. macOS may request access.")
        }.lineLimit(1).font(.callout).tint(.ocean).disabled(workspace.locked)
        Text(hint).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        let matches = result.matching(search, order: order, inactiveOnly: inactiveOnly, running: running, copiesOnly: copiesOnly)
        let visible = outdatedOnly && check != nil ? matches.filter { updates[$0.url] != nil } : matches
        inventory(result, visible: visible, updates: updates)
    }

    private var hint: String {
        if outdatedOnly { return "Known updates from your last check. Apps without a reliable match are excluded." }
        if copiesOnly { return "Copies share a bundle ID. Review each location before uninstalling." }
        if inactiveOnly { return "Based on Spotlight records. Running apps and unknown dates are excluded." }
        if order == .footprint { return "Includes protected Library data. Duplicate apps are ranked by bundle size alone. Cached app sizes can be up to a day old." }
        return "Open an app for details or check several to uninstall together. Refresh to remeasure cached sizes."
    }

    @ViewBuilder private func inventory(_ result: AppTriage, visible: [InstalledApp], updates: [URL: UpdateRow]) -> some View {
        let showSizes = measured != .name || !result.cached.isEmpty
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
                                    AppTitle(app: app, detail: result.caption(for: app, update: updates[app.url]))
                                    Spacer()
                                    if workspace.ignored.overlaps(app.url) {
                                        Text("Ignored").foregroundStyle(.secondary)
                                    } else {
                                        if app.blocked != nil {
                                            Image(systemName: "lock").accessibilityLabel("Restricted")
                                        }
                                        VStack(alignment: .trailing, spacing: 3) {
                                            if let size = (footprint ? result.footprints : result.sizes)[app.url] {
                                                Text((result.cached.contains(app.url) ? "Cached · " : "") + bytes(size))
                                                    .monospacedDigit().fontWeight(.medium)
                                            } else if measured != .name {
                                                Text(scanning ? "Checking…" : "Incomplete").foregroundStyle(.secondary)
                                            }
                                            SwiftUI.Group {
                                                if app.isRunning(running.contains) { Text("Running") }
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
            InventoryButton(coverage: result.inventory)
            Spacer()
            if footprint {
                let count = visible.filter { result.footprints[$0.url] != nil }.count
                Text("\(count) \(count == 1 ? "footprint" : "footprints") measured · Shared data excluded for copies")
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
                let hidden = marked.subtracting(visible.map(\.url)).count
                if hidden > 0 { Text("\(hidden) hidden").foregroundStyle(.orange) }
                Button("Clear") { marked.removeAll() }
            }
            Button("Review Uninstall (\(picks.count))") { selected = picks }
                .buttonStyle(.borderedProminent).disabled(picks.isEmpty || workspace.locked)
        }
    }
}

private extension AppTriage {
    func caption(for app: InstalledApp, update: UpdateRow?) -> String? {
        var parts = [String]()
        if let version = update?.offeredVersion { parts.append("Update to \(version)") }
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
    var didQuit: () -> Void = {}
    @State private var quitReview: InstalledApp?
    @State private var extras = Set<URL>()
    @State private var reset = false
    @State private var running = Set<String>()

    var body: some View {
        let removed = apps.first?.removed != nil
        let restricted = apps.count == 1 && apps.first?.blocked != nil
        let uninstall = !reset && !removed
        let plan = uninstall ? AppPlan.ready(apps, extras: extras, isRunning: running.contains)
            : AppPlan(apps, extras: extras, reset: reset)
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
                    Text(removed ? "Files left after removal" : "Review \(apps.count) apps")
                        .font(.title2.bold())
                }
                Spacer()
                if !restricted {
                    Text("\(extras.count) related \(extras.count == 1 ? "item" : "items") selected").foregroundStyle(.secondary)
                }
            }
            Text(reset
                ? "Keep the app. Choose caches or preferences to move to Trash. macOS may recreate settings."
                : "Optional files match the bundle ID or a verified app cache. Protected data stays in place.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 14) {
                    if uninstall {
                        ForEach(InstalledApp.Readiness.allCases, id: \.self) { state in
                            let matches = apps.filter { $0.readiness(isRunning: running.contains) == state }
                            if !matches.isEmpty {
                                Text("\(state.rawValue) · \(matches.count)").font(.headline)
                                ForEach(matches) { app in section(app) }
                            }
                        }
                    } else {
                        ForEach(apps) { app in section(app) }
                    }
                }
            }
            if !restricted {
                HStack {
                    if let plan, let size = CleanupOutcome.total(plan.items.map(\.bytes)) {
                        Text("\(bytes(size)) to Trash").font(.headline)
                    }
                    if uninstall && (plan?.apps.count ?? 0) < apps.count {
                        Text("Only ready apps will enter confirmation. Review the rest separately.")
                            .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer()
                    Button(removed ? "Review Leftovers…" : reset ? "Review Reset…" :
                           "Review Ready (\(plan?.apps.count ?? 0))…") {
                        guard let plan, workspace.rulesAreCurrent() else { return }
                        guard !plan.apps.contains(where: { $0.isRunning(appIsRunning) }) else {
                            workspace.error = "An app started running. Check the ready list again."
                            return
                        }
                        if apps.count == 1, uninstall, let app = apps.first {
                            workspace.toolRequest = ToolRequest(action: .uninstall(app, extras))
                        } else {
                            workspace.toolRequest = ToolRequest(action: .manageApps(plan))
                        }
                    }.buttonStyle(.borderedProminent).controlSize(.large)
                        .disabled(workspace.locked || plan == nil || (!uninstall && apps.contains { $0.isRunning(running.contains) }))
                }
            }
        }
        .onReceive(NSWorkspace.shared.publisher(for: \.runningApplications)) { apps in
            running = Set(apps.compactMap(\.bundleIdentifier))
            for app in self.apps where app.isRunning(running.contains) {
                extras.subtract(app.extras.map(\.url))
            }
        }
        .sheet(item: $quitReview) { app in
            AppQuitReview(workspace: workspace, app: app) {
                quitReview = nil
                didQuit()
            }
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
                }.fixedSize()
                if app.removed == nil && !workspace.ignored.overlaps(app.url) {
                    IgnoreButton(workspace: workspace, url: app.url)
                    RevealButton(url: app.url)
                }
            }
            Text(shortPath(app.removed?.url ?? app.url)).textSelection(.enabled)
                .foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
            Text(app.storageBreakdown.map { "\($0.name) \($0.bytes.map(bytes) ?? "unknown")" }.joined(separator: "   ·   "))
                .font(.callout).monospacedDigit().fixedSize(horizontal: false, vertical: true)
            if let inventory, apps.count == 1, !workspace.ignored.overlaps(app.url) {
                AppInformation(app: app, inventory: inventory, workspace: workspace)
            }
            if let blocked = app.blocked {
                Label(blocked, systemImage: "lock").foregroundStyle(.secondary)
            } else {
                if app.isRunning(running.contains) {
                    HStack {
                        Label("Quit \(app.name) and its helpers before continuing.", systemImage: "exclamationmark.triangle")
                            .foregroundStyle(.orange)
                        if !reset, app.removed == nil {
                            Button("Review Quit…") { quitReview = app }.disabled(workspace.locked)
                        }
                    }
                }
                if app.removed != nil {
                    Text("Restore the original app before putting back its eligible files.").font(.callout)
                } else {
                    if let reason = app.recoveryIssue {
                        Label("Manual recovery in Finder. \(reason)", systemImage: "folder")
                            .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    } else {
                        let picked = choices.filter { extras.contains($0.url) }.map(\.url) + (reset ? [] : [app.url])
                        let eligible = picked.filter { app.recoveryPaths.contains($0) }.count
                        if !picked.isEmpty {
                            Label("Recovery Center · \(eligible) of \(picked.count) selected items eligible",
                                  systemImage: "arrow.uturn.backward.circle")
                                .font(.callout).foregroundStyle(.secondary)
                        }
                    }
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
                    row(item, app: app, locked: false).disabled(app.isRunning(running.contains))
                }
            }
            if !app.protectedData.isEmpty {
                let total = CleanupOutcome.total(app.protectedData.map(\.bytes)).map(bytes) ?? "Incomplete"
                DisclosureGroup((app.sharedData ? "Shared or unverified data" : "Protected data") + " · " + total) {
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
                if locked {
                    Text(ItemInsight.related(item, app: app, protected: true).detail)
                        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                } else if app.recoveryPaths.contains(item.url) {
                    Label("Eligible for Recovery Center", systemImage: "arrow.uturn.backward.circle")
                        .font(.caption).foregroundStyle(.secondary)
                } else {
                    Label("Manual recovery in Finder", systemImage: "folder")
                        .font(.caption).foregroundStyle(.secondary)
                }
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
    @State private var details: UpdateRow?

    var body: some View {
        let copies = inventory.copies(of: app)
        HStack {
            Label(inventory.sources[app.url] ?? "Source unknown", systemImage: "shippingbox")
                .help("Based on local receipts. This does not verify the publisher.")
            Spacer()
            let date = inventory.lastUsed[app.url]?.formatted(date: .abbreviated, time: .omitted)
            Text(date.map { "Last used \($0)" } ?? "Last use unknown")
        }.font(.callout).foregroundStyle(.secondary)
        HStack {
            if let report = workspace.visibleUpdates, let update = report.rows.first(where: { $0.app.sameInstallation(as: app) }) {
                let title = update.incompatible ? "Requires a newer macOS" : update.available ?
                    "Update available · \(update.offeredVersion ?? "Review")" : update.checked ? "No newer version found" : "Version not compared"
                Button(title) { details = update }.buttonStyle(.link)
                    .help("Show details from the update check on \(report.date.formatted(date: .abbreviated, time: .shortened))")
            } else {
                Text("No matching update check").foregroundStyle(.secondary)
            }
            Spacer()
            Button("App Updates") { workspace.page = .updates }
            Button("Review Background Items…") {
                workspace.startupOwner = app.url
                workspace.page = .startup
            }
        }.tint(.ocean).lineLimit(1).disabled(workspace.locked)
            .sheet(item: $details) { UpdateDetails(original: $0, workspace: workspace) }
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

private struct AppQuitReview: View {
    let workspace: Workspace
    let app: InstalledApp
    let didQuit: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var waiting = false
    @State private var declined = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Ask \(app.name) to quit?").font(.title2.bold())
            Text(verbatim: app.url.path).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            Inspection(title: "Verifying the running copy…", load: { [app, ignored = workspace.ignored] in
                CleanupBlocker.uninstallTarget(for: app, ignoring: ignored)
            }) { target in
                if let target, !declined {
                    Text("Process \(target.pid) · \(target.bundleID)").font(.callout)
                    Text("Save your work first. A normal quit won’t uninstall the app. After it quits, TidyBeacon will check the selection again and clear optional file choices.")
                        .fixedSize(horizontal: false, vertical: true)
                    HStack {
                        Spacer()
                        Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                        Button(waiting ? "Waiting…" : "Ask to Quit") {
                            guard !waiting, !workspace.locked, workspace.rulesAreCurrent() else { return }
                            waiting = true
                            Task {
                                let quit = await target.quitForUninstall(app, ignoring: workspace.ignored, approved: true)
                                waiting = false
                                if quit { didQuit() } else { declined = true }
                            }
                        }.buttonStyle(.borderedProminent).disabled(workspace.locked)
                    }.disabled(waiting)
                } else {
                    Text(declined ? "Couldn’t confirm that the app quit. Check for unsaved work and close it manually." :
                         "Couldn’t verify a single signed foreground copy at this path. Quit the app and helpers manually.")
                        .fixedSize(horizontal: false, vertical: true)
                    Button("Close") { dismiss() }.keyboardShortcut(.cancelAction)
                }
            }
        }.frame(width: 410).padding(22).interactiveDismissDisabled(waiting)
    }
}
