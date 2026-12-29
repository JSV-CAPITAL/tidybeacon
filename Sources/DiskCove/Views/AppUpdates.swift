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
        case .eligible: row.installable != nil
        case .manual: row.available && row.installable == nil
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
    @State private var showCoverage = false
    @State private var showPending = false
    @State private var guided = false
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
                Button(workspace.beaconUpdates.offer == nil ? "TidyBeacon…" : "Update TidyBeacon…") {
                    workspace.beaconUpdates.open()
                }.disabled(workspace.locked)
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

            InterruptedPublisherUpdates(workspace: workspace)
            if workspace.pendingUpdates.count > 0 {
                HStack {
                    Button("Remaining updates (\(workspace.pendingUpdates.count))") { showPending = true }
                        .popover(isPresented: $showPending) {
                            VStack(alignment: .leading, spacing: 10) {
                                Text("Saved on this Mac").font(.headline)
                                ScrollView {
                                    VStack(alignment: .leading) {
                                        ForEach(Array(workspace.pendingUpdates.names.enumerated()), id: \.offset) { Text($0.element) }
                                    }.frame(maxWidth: .infinity, alignment: .leading)
                                }.frame(maxHeight: 140)
                                Text("\(workspace.pendingUpdates.manualCount) manual. Rechecking offers only matching direct updates for review. Tracked manual updates clear when their installed versions reach the goal. Changed or hidden items may remain here.")
                                    .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                                Button("Forget Queue") {
                                    showPending = false
                                    workspace.pendingUpdates = PendingUpdates()
                                }
                            }.padding().frame(width: 300)
                        }
                    Spacer()
                    Button("Recheck & Review…") { workspace.checkUpdates(resuming: true) }
                }.disabled(workspace.locked)
            }
            SystemUpdateCheck(workspace: workspace)
            VersionSchedule(workspace: workspace)
            if !workspace.verifyingUpdates.isEmpty || workspace.verificationNote != nil {
                HStack {
                    VStack(alignment: .leading, spacing: 3) {
                        if let note = workspace.verificationNote { Text(note).lineLimit(2).help(note) }
                        if !workspace.verifyingUpdates.isEmpty {
                            Text("Checking installed versions locally for up to 10 minutes…").foregroundStyle(.secondary)
                        }
                    }.font(.callout)
                    Spacer()
                    Button(workspace.verifyingUpdates.isEmpty ? "Dismiss" : "Stop Checking") {
                        workspace.endVerification()
                        workspace.verificationNote = nil
                    }
                }
            }
            if let report = workspace.visibleUpdates {
                if !report.warnings.isEmpty {
                    UpdateWarnings(warnings: report.warnings)
                }
                if workspace.includeStore { storeActions(report) }
                results(report)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 18) {
                        detail("arrow.down.circle", "Compare locally by default",
                               "TidyBeacon downloads the public Homebrew catalog and matches versions on this Mac. It sends no app identifiers for this comparison.")
                        detail("macwindow", "Expand your coverage",
                               "Open Sources to check purchases with Apple and supported releases with publishers, including selected Sparkle feeds. Review available updates and release notes before opening the official update channel.")
                        if workspace.brew.available || workspace.includePublishers {
                            detail("shippingbox", "Review one or more updates",
                                   "Choose supported publishers or Homebrew in Sources. Review eligible updates together and check each result in Activity.")
                        }
                    }.padding(20).frame(maxWidth: .infinity, alignment: .leading).panel()
                }
            }
        }.onChange(of: workspace.updates?.date) {
            details = nil
            selection.removeAll()
        }.sheet(isPresented: $guided) { GuidedUpdates(workspace: workspace) }
        .sheet(item: $details) { row in
            UpdateDetails(original: row, workspace: workspace)
        }
    }

    @ViewBuilder private var ignoredMenu: some View {
        let count = maintenance.ignoredUpdates.count + maintenance.deferredUpdates.count
        if count > 0 {
            Menu("Hidden (\(count))") {
                ForEach(maintenance.deferredUpdates.keys.sorted(), id: \.self) { key in
                    if let choice = maintenance.deferredUpdates[key] {
                        let name = workspace.updates?.rows.first { $0.app.bundleID.lowercased() == key }?.app.name ?? key
                        let reminder = choice.remindAt.map { " · \($0.formatted(date: .abbreviated, time: .shortened))" } ?? ""
                        Button("Show \(name) \(choice.version)\(reminder)") { maintenance.deferredUpdates[key] = nil }
                    }
                }
                ForEach(maintenance.ignoredUpdates.sorted(), id: \.self) { id in
                    Button("Show \(id)") { maintenance.ignoredUpdates.remove(id) }
                }
                Divider()
                Button("Show All") {
                    maintenance.ignoredUpdates.removeAll()
                    maintenance.deferredUpdates.removeAll()
                }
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

    @ViewBuilder private func storeActions(_ report: UpdateCheck) -> some View {
        let remaining = report.manualStoreCount(.waiting)
        let failed = report.manualStoreCount(.failed)
        if remaining + failed > 0 {
            HStack(spacing: 10) {
                Text("App Store · \(remaining) unchecked · \(failed) failed. Each action sends up to 96 purchase IDs to Apple.")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                Spacer()
                if remaining > 0 {
                    Button("Continue Checking") { workspace.continueStoreChecks(retry: false) }
                }
                if failed > 0 {
                    Button("Retry Failed") { workspace.continueStoreChecks(retry: true) }
                }
            }.disabled(workspace.locked)
        }
    }

    private func results(_ report: UpdateCheck) -> some View {
        let matches = report.rows.filter {
            (query.isEmpty || $0.app.name.localizedCaseInsensitiveContains(query)) && filter.includes($0)
        }
        let coverage = report.coverage
        let eligible = matches.compactMap(\.installable)
        let selected = eligible.filter { selection.contains($0.appURL) }
        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                TextField("Search apps", text: $query)
                Picker("Show", selection: $filter) {
                    ForEach(UpdateFilter.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }.fixedSize()
                Button("Coverage") { showCoverage = true }
                    .popover(isPresented: $showCoverage) {
                        ScrollView {
                            VStack(alignment: .leading, spacing: 10) {
                                Text("Update coverage").font(.headline)
                                Text("All visible installations before search and filters. Hidden apps and skipped entries are excluded.")
                                    .foregroundStyle(.secondary)
                                ForEach(UpdateRow.Coverage.allCases, id: \.self) { category in
                                    LabeledContent(category.rawValue) {
                                        Text(coverage[category, default: 0].formatted()).monospacedDigit()
                                    }
                                }
                                Divider()
                                Text("Open an app’s details for requirements and reasons. Check Sources to compare more versions.")
                                    .foregroundStyle(.secondary)
                                Divider()
                                InventoryDetails(coverage: report.inventory)
                                Text("Read-only apps use local catalog matches only. No App Store or publisher lookup is made for those copies.")
                                    .foregroundStyle(.secondary)
                            }.padding(18)
                        }.frame(width: 390, height: 440)
                    }
                let manual = coverage[.manual, default: 0]
                if manual > 0 {
                    Button("Guided (\(manual))…") { guided = true }
                        .help("Review all manual updates by source and track their installed versions.")
                }
                ignoredMenu
            }
            if !eligible.isEmpty {
                HStack {
                    Text("\(eligible.count) eligible to install").font(.headline)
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
            } else if workspace.includeBrew || workspace.includePublishers {
                Text("No eligible in-app updates shown. Check the source or use the app’s updater.")
                    .font(.callout).foregroundStyle(.secondary)
            }
            if matches.isEmpty {
                let empty = workspace.updates?.rows.isEmpty == true ? "No supported apps found" : "All results hidden"
                ContentUnavailableView(report.rows.isEmpty ? empty : "No results for this filter",
                    systemImage: "magnifyingglass", description: Text("Only readable apps in Applications and ~/Applications are listed."))
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(matches.sorted { $0.available && !$1.available }) { row in
                            HStack(spacing: 12) {
                                if row.installable != nil {
                                    Toggle("Select \(row.app.name)", isOn: Binding(get: { selection.contains(row.id) },
                                        set: { if $0 { selection.insert(row.id) } else { selection.remove(row.id) } }))
                                        .labelsHidden().disabled(workspace.locked)
                                }
                                Image(nsImage: NSWorkspace.shared.icon(forFile: row.id.path))
                                    .resizable().frame(width: 36, height: 36).accessibilityHidden(true)
                                VStack(alignment: .leading, spacing: 4) {
                                    HStack(spacing: 6) {
                                        Text(row.app.name).font(.headline).lineLimit(1)
                                        if let reason = row.app.blocked {
                                            Text("Read-only").font(.caption).foregroundStyle(.secondary).help(reason)
                                        }
                                    }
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
                                    if let version = row.offeredVersion, row.available {
                                        Button("Skip Version \(version)") { deferRow(row) }
                                        Button("Remind Me Tomorrow") { deferRow(row, days: 1) }
                                        Button("Remind Me in a Week") { deferRow(row, days: 7) }
                                        Divider()
                                    }
                                    Button("Ignore Updates for \(row.app.name)") {
                                        maintenance.deferredUpdates.removeValue(forKey: row.app.bundleID.lowercased())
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
            Text("Use ⓘ for details or ••• to skip a release or set a reminder. Manual updates are rechecked locally.")
                .font(.callout).foregroundStyle(.secondary)
        }.onChange(of: query) { selection.removeAll() }
        .onChange(of: filter) { selection.removeAll() }
    }

    private func deferRow(_ row: UpdateRow, days: Int? = nil) {
        guard !workspace.locked else { return }
        workspace.deferUpdate(row, until: days.flatMap { Calendar.current.date(byAdding: .day, value: $0, to: .now) })
        selection.formIntersection(workspace.visibleUpdates?.rows.map(\.id) ?? [])
    }

    private func review(_ items: [AppUpgrade]) {
        guard let queue = UpdateQueue(items) else {
            workspace.error = "Multiple copies match the same app. Review each copy separately."
            return
        }
        workspace.toolRequest = ToolRequest(action: .upgrade(queue))
    }

    private func version(_ row: UpdateRow) -> String {
        if let update = row.installable { return "\(update.installed) → \(update.latest) · \(update.source)" }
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
        case .appStore: return "\(current) · App Store · \(row.storeLookup?.status.rawValue ?? "Not checked")"
        default: return row.app.declaresSparkle ? "\(current) · Check in app (Sparkle)" : "\(current) · Not compared"
        }
    }

    @ViewBuilder private func action(_ row: UpdateRow) -> some View {
        if let update = row.installable {
            Button("Review Update…") { review([update]) }
                .disabled(workspace.locked)
        } else if row.incompatible {
            Button("Requirements…") { details = row }
        } else if let release = row.release {
            Button(release.source == "App Store" ? "App Store ↗" : "Publisher ↗") { workspace.openUpdate(release.destination, for: row) }
        } else if row.catalog?.status == .appStore {
            Button("App Store ↗") { openStore() }
        } else if row.available, let match = row.catalog, let url = match.publisherURL ?? match.releaseURL {
            Button(match.publisherURL == nil ? "Release Info ↗" : "Publisher ↗") { workspace.openUpdate(url, for: row) }
        } else if row.app.declaresSparkle {
            Button("Show App") { reveal(row.id) }.help("Open the app in Finder and choose Check for Updates in its app menu.")
        }
    }

    private func openStore() {
        workspace.openUpdate(URL(string: "macappstore://showUpdatesPage")!)
    }
}

private struct InterruptedPublisherUpdates: View {
    let workspace: Workspace
    @State private var pending = [PublisherRecovery]()
    @State private var reviewing: PublisherRecovery?

    var body: some View {
        VStack {
            if !pending.isEmpty {
                HStack {
                    Label("Interrupted publisher update", systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.orange)
                    Spacer()
                    Menu("Review…") {
                        ForEach(pending) { item in
                            Button(item.name) { reviewing = item }
                        }
                    }.fixedSize().disabled(workspace.locked)
                    Button("Refresh") { Task { await refresh() } }.disabled(workspace.locked)
                }
            }
        }.task(id: workspace.moving) {
            if !workspace.moving { await refresh() }
        }.sheet(item: $reviewing) { item in
            VStack(alignment: .leading, spacing: 14) {
                Text("Review \(item.name) update").font(.title2.bold())
                if let installed = item.installedVersion {
                    Text("Installed version \(installed)").font(.headline)
                    if let action = item.preparation, let version = item.intendedVersion {
                        Text("Preparation of \(version) stopped before installation. Keep \(installed).")
                        switch action {
                        case .eject(let volume):
                            Text("Eject only the verified read-only volume below. Review its disk image separately after ejection.")
                            Text(volume.path).textSelection(.enabled)
                        case .trashImage:
                            Text("Move the detached release.dmg to Trash and clear its empty staging folders and recovery record.")
                        case .clear:
                            Text("Clear the empty staging folders and recovery record.")
                        }
                    } else if let staged = item.stagedVersion {
                        Text(item.canRestore
                             ? "Keep \(installed) and move \(staged) to Trash, or restore \(staged) and move \(installed) to Trash."
                             : "Keep \(installed) and move the unused \(staged) copy to Trash.")
                    } else {
                        Text("The staging folder is empty. Verify the installed version and clear the recovery record.")
                    }
                    Text("Quit \(item.name) first. TidyBeacon checks the saved copies and signatures again before making changes.")
                        .foregroundStyle(.secondary)
                } else {
                    Text("The record, app, disk image or staging contents couldn’t be verified. Inspect them manually. Nothing will be moved or ejected.")
                }
                if let app = item.appURL, let stage = item.stageURL {
                    Text(app.path).textSelection(.enabled)
                    Text(stage.path).textSelection(.enabled)
                    Button("Show Staging Folder") { reveal(stage) }
                }
                Divider()
                HStack {
                    Button("Cancel") { reviewing = nil }.keyboardShortcut(.cancelAction)
                    Spacer()
                    if let installed = item.installedVersion {
                        if item.canRestore, let staged = item.stagedVersion {
                            Button("Restore \(staged)", role: .destructive) { resolve(item, restore: true) }
                        }
                        switch item.preparation {
                        case .eject:
                            Button("Eject Verified Volume") { resolve(item, restore: false) }
                        case .trashImage:
                            Button("Move Image to Trash", role: .destructive) { resolve(item, restore: false) }
                        case .clear, nil:
                            Button(item.stagedVersion == nil ? "Verify and Clear" : "Keep \(installed)") {
                                resolve(item, restore: false)
                            }
                        }
                    }
                }
            }.padding(22).frame(width: 510).fixedSize(horizontal: false, vertical: true)
        }
    }

    private func refresh() async {
        let items = await Task.detached(priority: .utility) { PublisherRecovery.pending() }.value
        if !Task.isCancelled, !workspace.moving { pending = items }
    }

    private func resolve(_ item: PublisherRecovery, restore: Bool) {
        guard !workspace.locked else { return }
        reviewing = nil
        workspace.moving = true
        workspace.phase = "Verifying \(item.name)…"
        Task {
            defer {
                workspace.updates = nil
                workspace.phase = ""
                workspace.moving = false
            }
            do {
                try await Task.detached(priority: .userInitiated) {
                    try item.resolve(restorePrevious: restore, isRunning: appIsRunning)
                }.value
            } catch {
                workspace.error = "Couldn’t complete recovery for \(item.name). \(error.localizedDescription) Review the current copies again."
            }
        }
    }
}

struct VersionSchedule: View {
    let workspace: Workspace
    @State private var showingSources = false

    private var scheduleDetails: some View {
        let settings = workspace.maintenance
        return VStack(alignment: .leading, spacing: 10) {
            Text("Scheduled sources").font(.headline)
            Text("These choices persist separately from manual checks. Turning the schedule off forgets them. Failed requests retry once after an hour. Other sources keep their own dates.")
            ForEach(VersionSource.allCases, id: \.self) { source in
                Divider()
                if source == .catalog {
                    Text("Public catalog · Compared locally").fontWeight(.semibold)
                } else {
                    Toggle(source.rawValue, isOn: Binding(get: {
                        settings.versionSources.records[source] != nil
                    }, set: { settings.scheduleVersionSource(source, enabled: $0) }))
                    .toggleStyle(.checkbox).disabled(workspace.locked || settings.updateSchedule == .off)
                    Text(source == .store ?
                        "Sends up to 96 eligible purchased app identifiers to Apple per check. Regional listings can differ from your account." :
                        "Requests to supported publishers or GitHub can reveal which apps you have.")
                        .foregroundStyle(.secondary)
                    if source == .publishers && settings.versionSources.publisherApprovalPending {
                        Text("Publisher checks are off because the source list changed. Review the list in Sources before enabling scheduled checks again.")
                            .foregroundStyle(.orange)
                    }
                }
                if let record = settings.versionSources.records[source] {
                    if source == .store {
                        Toggle("Rotate through all eligible purchases", isOn: Binding(get: {
                            settings.versionSources.records[.store]?.storeOffset != nil
                        }, set: { settings.rotateStoreChecks($0) }))
                            .toggleStyle(.checkbox).disabled(workspace.locked)
                        Text("Off checks the first 96. Turning this on sends later IDs on future scheduled checks. Only a position is saved.")
                            .foregroundStyle(.secondary)
                    }
                    if let result = record.coverage, let checked = record.checked {
                        Text("\(checked.formatted()) · \(result.matched) of \(result.total) \(source == .catalog ? "apps compared" : "listings verified")")
                        if result.limited > 0 { Text("\(result.limited) outside this batch").foregroundStyle(.orange) }
                        if result.failed { Text("Some requests failed").foregroundStyle(.orange) }
                    } else { Text("No check recorded yet") }
                    Text("\(record.retrying ? "Retry" : "Next") · \(record.next.formatted())").foregroundStyle(.secondary)
                }
            }
            Button("Done") { showingSources = false }.frame(maxWidth: .infinity, alignment: .trailing)
        }.font(.callout).fixedSize(horizontal: false, vertical: true).padding(16).frame(width: 400)
    }

    var body: some View {
        @Bindable var settings = workspace.maintenance
        let check = settings.pendingVersions ?? workspace.updates
        return VStack(alignment: .leading, spacing: 6) {
            HStack {
                Picker("Online version checks", selection: $settings.updateSchedule) {
                    ForEach(Cadence.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }.fixedSize().disabled(workspace.locked)
                if settings.updateSchedule != .off {
                    Button("Sources & Coverage (\(settings.versionSources.records.count))") { showingSources = true }
                        .popover(isPresented: $showingSources) { scheduleDetails }
                }
                Spacer()
                if settings.checkingVersions {
                    ProgressView().controlSize(.small)
                    Button("Cancel Check") { settings.interrupt() }
                } else if let next = settings.nextUpdate {
                    Text("Next · \(next.formatted(date: .abbreviated, time: .shortened))")
                        .font(.callout).foregroundStyle(.secondary)
                }
            }
            Text("Checks run while TidyBeacon is open. Only the public catalog is enabled by default. Scheduled results are advisory. Use a manual check before installation.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if !settings.dueUpdates.isEmpty {
                HStack {
                    Label("Update reminders due · \(settings.dueUpdates.count)", systemImage: "bell")
                    Button("Check Again") { workspace.page = .updates; workspace.checkUpdates() }.disabled(workspace.locked)
                    Button("Dismiss") { for id in settings.dueUpdates { settings.deferredUpdates[id] = nil } }
                }
            }
            if let problem = settings.versionProblem {
                Label(problem, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
            }
            if let check, workspace.page == .assistant || settings.pendingVersions != nil {
                let count = settings.visible(check).rows.filter(\.available).count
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
