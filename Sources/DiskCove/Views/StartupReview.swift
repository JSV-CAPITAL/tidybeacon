import SwiftUI
import ServiceManagement
import CoveCore

struct StartupReview: View {
    let workspace: Workspace
    let metrics: Metrics
    @State private var revision = 0
    @State private var query = ""
    @State private var filter = Filter.all
    @State private var usage = [URL: BackgroundItems.Usage]()
    @AppStorage("reviewedHelpers") private var saved = Data()
    @State private var changedOnly = false
    @State private var showingCoverage = false

    private enum Filter: String, CaseIterable {
        case all = "All items", live = "Observed running", missing = "Missing programs"
        case embedded = "App components", editable = "Editable agents"
        case review = "Needs review", enabled = "Other enabled user agents"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Background Items").font(.title2.bold())
                Spacer()
                Button("Login Items in Settings…") { SMAppService.openSystemSettingsLoginItems() }.tint(.ocean)
                Button { usage = [:]; revision += 1 } label: { Label("Rescan", systemImage: "arrow.clockwise") }
                    .tint(.ocean)
            }
            Text("Enabled items can be idle. Live readings require a unique executable match in your account. Descriptions are based on names and component types.")
                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            LaunchMonitor(workspace: workspace)
            if let owner = workspace.startupOwner {
                HStack {
                    Label(owner.lastPathComponent, systemImage: "app").lineLimit(1).truncationMode(.middle).help(owner.path)
                    Spacer()
                    Button("Show All Apps") { workspace.startupOwner = nil }.tint(.ocean)
                }
            }
            Inspection(title: "Checking startup settings and app components…", load: {
                [startup = workspace.startup, applications = workspace.applications, ignored = workspace.ignored] in
                try BackgroundItems(startup: startup, applications: applications, ignoring: ignored)
            }) { report in
                results(report)
                    .task(id: metrics.health.processes?.date) {
                        guard let processes = metrics.health.processes else { usage = [:]; return }
                        let job = Task.detached(priority: .utility) { report.usage(in: processes) }
                        let result = await withTaskCancellationHandler { await job.value } onCancel: { job.cancel() }
                        if !Task.isCancelled { usage = result }
                    }
            }.id(revision)
        }.onAppear {
            if workspace.reviewTool == .startup { filter = .review }
            if workspace.reviewTool == .agents { filter = .enabled }
        }
    }

    private func matches(_ entry: BackgroundItems.Entry) -> Bool {
        if let owner = workspace.startupOwner, entry.owner != owner { return false }
        if !query.isEmpty {
            let terms = [entry.label, entry.kind, entry.explanation, entry.owner?.path ?? "", entry.agent?.program ?? ""]
            guard terms.contains(where: { $0.localizedCaseInsensitiveContains(query) }) else { return false }
        }
        switch filter {
        case .all: return true
        case .live: return usage[entry.id] != nil
        case .missing: return entry.missing
        case .embedded: return entry.agent == nil
        case .editable: return !entry.missing && entry.agent.map { $0.blocked == nil && $0.enabled != nil } == true
        case .review, .enabled:
            guard let item = entry.agent else { return false }
            return item.enabled == true && item.source == .userAgent && item.needsReview == (filter == .review)
        }
    }

    private func results(_ report: BackgroundItems) -> some View {
        let baseline = try? JSONDecoder().decode(StartupReport.Baseline.self, from: saved)
        let changes = report.entries.reduce(into: [URL: StartupReport.Baseline.Change]()) { result, item in
            if let baseline { result[item.id] = item.change(from: baseline) }
        }
        let firstVerified = changes.values.filter { $0 == .firstVerified }.count
        let visible = report.entries.filter { matches($0) && (!changedOnly || baseline == nil || changes[$0.id] != nil) }
        let groups = Dictionary(grouping: visible, by: { $0.owner?.path ?? "" })
        return VStack(alignment: .leading, spacing: 12) {
            comparison(report, baseline: baseline, count: changes.count - firstVerified, firstVerified: firstVerified)
            let launch = report.launch
            if !launch.issues.isEmpty || !report.appIssues.isEmpty || !launch.placeholders.isEmpty ||
                !launch.warnings.isEmpty || !report.protectedApps.isEmpty {
                HStack {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("Launch gaps \(launch.issues.count) · App gaps \(report.skippedApps) · Protected \(report.protectedApps.count) · Empty placeholders \(launch.placeholders.count)")
                        if let warning = launch.warnings.first {
                            Text(warning).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
                        }
                    }.font(.callout)
                    Spacer()
                    Button("Review Coverage…") { showingCoverage = true }.tint(.ocean)
                }.sheet(isPresented: $showingCoverage) { coverage(report) }
            }
            HStack {
                TextField("Search items, apps or programs", text: $query).textFieldStyle(.roundedBorder)
                Picker("Review", selection: $filter) {
                    ForEach(Filter.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }.labelsHidden().fixedSize()
            }
            if visible.isEmpty {
                ContentUnavailableView("No matching items", systemImage: "magnifyingglass",
                    description: Text("Check filters and app coverage. Settings may list additional login items."))
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(groups.keys.sorted(), id: \.self) { path in
                            Text(path.isEmpty ? "Other helpers" : shortPath(URL(filePath: path, directoryHint: .isDirectory)))
                                .font(.headline).foregroundStyle(Color.ocean).lineLimit(1).truncationMode(.middle)
                                .frame(maxWidth: .infinity, alignment: .leading).padding(.top, 14)
                            ForEach(groups[path] ?? []) { entry in
                                row(entry, change: changes[entry.id], baseline: baseline)
                                Divider()
                            }
                        }
                    }.padding(.horizontal, 16)
                }.panel()
            }
            Text("\(visible.count) of \(report.entries.count) items · Changes apply to future launches.")
                .font(.callout).foregroundStyle(.secondary)
        }
    }

    private func coverage(_ report: BackgroundItems) -> some View {
        VStack(alignment: .leading, spacing: 15) {
            Text("Background Items coverage").font(.title2.bold())
            Text("Launch checks cover your agents, shared agents and system daemons. App checks look inside local applications. Retry checks both sources before allowing changes.")
                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 12) {
                    ForEach(report.launch.warnings, id: \.self) { Text($0).foregroundStyle(.orange) }
                    issueList("Launch folders and records", report.launch.issues)
                    issueList("Apps and components", report.appIssues)
                    InventoryDetails(coverage: report.inventory, showIssues: false)
                    if !report.launch.placeholders.isEmpty {
                        Text("Empty placeholders").font(.headline)
                        Text("These files contain empty dictionaries. They define no launch job or label. TidyBeacon leaves them alone and checks again before changing a launch setting.")
                        ForEach(report.launch.placeholders, id: \.self) { url in
                            Text(shortPath(url)).textSelection(.enabled)
                        }
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
            Divider()
            HStack {
                Button("Login Items in Settings…") { SMAppService.openSystemSettingsLoginItems() }
                Spacer()
                Button("Done") { showingCoverage = false }.keyboardShortcut(.cancelAction)
                Button("Retry Scan") {
                    showingCoverage = false
                    usage = [:]
                    revision += 1
                }.buttonStyle(.borderedProminent).disabled(workspace.locked)
            }
        }.padding(22).frame(width: 590, height: 435)
    }

    @ViewBuilder private func issueList(_ title: String, _ issues: [BackgroundIssue]) -> some View {
        if !issues.isEmpty {
            Text(title).font(.headline)
            ForEach(Array(issues.enumerated()), id: \.offset) { _, issue in
                VStack(alignment: .leading, spacing: 3) {
                    Text(shortPath(issue.url)).textSelection(.enabled)
                    Text(issue.reason).foregroundStyle(.secondary)
                }
            }
        }
    }

    private func comparison(_ report: BackgroundItems, baseline: StartupReport.Baseline?, count: Int,
                            firstVerified: Int) -> some View {
        let scope = saved.isEmpty || baseline != nil ? report.reviewScope(replacing: baseline) : nil
        let title = switch scope {
        case .verifiedApps: "Save Verified Baseline"
        case .launchOnly: "Save Launch Baseline"
        default: baseline == nil ? "Save Baseline" : "Mark All Reviewed"
        }
        return HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                if let baseline {
                    Text("\(count) new or changed since \(baseline.date.formatted(date: .abbreviated, time: .shortened))").font(.headline)
                    if !baseline.includesComponents {
                        Text("Comparing launch records only.").foregroundStyle(.secondary)
                    } else if baseline.isPartial {
                        Text("Partial baseline · Comparing apps verified in both scans.").foregroundStyle(.secondary)
                    }
                    if firstVerified > 0 {
                        Text("\(firstVerified) first verified · No comparable earlier evidence.").foregroundStyle(.secondary)
                    }
                    Toggle(firstVerified > 0 ? "Only new, changed or first verified" : "Only new or changed",
                           isOn: $changedOnly).toggleStyle(.checkbox)
                } else {
                    Text(saved.isEmpty ? "Spot new background items" : "Couldn’t read saved helper details").font(.headline)
                }
                SwiftUI.Group {
                    switch scope {
                    case .verifiedApps:
                        Text("Save launch records and \(report.verifiedAppCount) verified \(report.verifiedAppCount == 1 ? "app" : "apps"). Apps with gaps stay out.")
                    case .launchOnly:
                        Text("Only launch records can be saved. App coverage is incomplete or over the limit.")
                    case .complete:
                        if baseline == nil { Text("Save local fingerprints for all verified items, including filtered results.") }
                    case nil:
                        Text(saved.isEmpty ? "Review coverage before saving. The limit is 2,000 items." :
                            "Your last baseline is preserved. Review coverage before saving.")
                    }
                }.foregroundStyle(.secondary)
            }.fixedSize(horizontal: false, vertical: true)
            Spacer()
            if !saved.isEmpty {
                Button("Forget") { saved = Data(); changedOnly = false }
                    .help("Forget the saved comparison. Helpers stay in place.").tint(.ocean)
            }
            Button(title) {
                guard let snapshot = report.reviewBaseline(replacing: baseline),
                      let data = try? JSONEncoder().encode(snapshot) else {
                    workspace.error = "Couldn’t save the helper comparison."
                    return
                }
                saved = data
                changedOnly = false
            }.disabled(scope == nil).tint(.ocean)
                .help("Save verified items, including filtered results. Protected apps are excluded.")
        }.font(.callout).padding(12).panel()
    }

    private func row(_ entry: BackgroundItems.Entry, change: StartupReport.Baseline.Change?, baseline: StartupReport.Baseline?) -> some View {
        let agent = entry.agent
        let manual = agent.flatMap { baseline?.changes(for: $0) } ?? []
        let automatic = agent.flatMap { workspace.maintenance.startupMonitor?.reasons(for: $0) } ?? []
        let status = agent?.enabled.map { $0 ? "Enabled" : "Disabled" } ?? (agent == nil ? "Installed" : "Setting unknown")
        let path = agent?.program ?? shortPath(entry.id)
        return HStack(spacing: 12) {
            Image(systemName: agent == nil ? "puzzlepiece.extension" : "gearshape.2")
                .font(.title2).foregroundStyle(Color.ocean).frame(width: 28)
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    if let change {
                        Text(manual.isEmpty ? change.rawValue : manual.map(\.rawValue).joined(separator: " · "))
                            .font(.caption.bold()).foregroundStyle(.orange)
                    }
                    Text(entry.label).font(.headline).lineLimit(1).truncationMode(.middle).help(entry.label)
                }
                if !automatic.isEmpty {
                    Text("Last monitor alert · \(automatic.map(\.rawValue).joined(separator: " · "))")
                        .font(.caption.bold()).foregroundStyle(.orange)
                }
                Text(entry.explanation).font(.callout).fixedSize(horizontal: false, vertical: true)
                Text(path).font(.callout).lineLimit(1).truncationMode(.middle).help(path).textSelection(.enabled)
                Text("\(entry.kind) · \(status)").font(.caption).foregroundStyle(.secondary)
                if let load = usage[entry.id] {
                    let cpu = load.cpu?.formatted(.percent.precision(.fractionLength(1))) ?? "—"
                    Text("Running · CPU \(cpu) · \(bytes(load.memory)) memory").font(.callout).monospacedDigit().foregroundStyle(Color.ocean)
                } else if entry.missing || agent?.needsReview == true {
                    Text(entry.missing ? "Possible orphan · Missing program" : "Check this helper’s identity and permissions.")
                        .font(.caption).foregroundStyle(.orange)
                } else {
                    Text("Activity unknown").font(.caption).foregroundStyle(.secondary)
                }
            }
            Spacer()
            if let agent, agent.blocked == nil, let enabled = agent.enabled, !entry.missing {
                Button(enabled ? "Disable…" : "Enable…") {
                    workspace.toolRequest = ToolRequest(action: .startup(agent, enabled: !enabled))
                }.disabled(workspace.locked).tint(.ocean).accessibilityHint(agent.label)
            } else {
                Label("Read-only", systemImage: "lock").font(.callout).foregroundStyle(.secondary)
                    .help(agent?.blocked ?? "Review this component in its app or System Settings.")
            }
            RevealButton(url: entry.id)
        }.padding(.vertical, 12)
    }
}

private struct LaunchMonitor: View {
    let workspace: Workspace
    @State private var confirming = false
    @State private var details = false
    private var maintenance: Maintenance { workspace.maintenance }

    var body: some View {
        let monitor = maintenance.startupMonitor
        return HStack {
            Toggle("Monitor launch jobs", isOn: Binding(get: { monitor != nil }, set: { _ in confirming = true }))
                .toggleStyle(.switch)
            if maintenance.checkingStartup {
                ProgressView().controlSize(.small)
            } else if let monitor, let date = monitor.date {
                Text(monitor.incomplete ? "Incomplete" : "\(monitor.checked) checked · \(date.formatted())")
                if monitor.unverified > 0 { Text("\(monitor.unverified) unverified").foregroundStyle(.orange) }
            }
            Spacer()
            if let issue = maintenance.startupIssue {
                Text(issue).foregroundStyle(.orange)
                Button("Refresh") { maintenance.loadStartup() }
            } else if monitor != nil {
                Button("Check Now") { maintenance.pollStartup(workspace, force: true) }
                    .disabled(workspace.locked || maintenance.coverageBusy)
            }
            Button(monitor?.event == nil ? "Details" : "Review Alert") { details.toggle() }
                .popover(isPresented: $details) {
                    VStack(alignment: .leading, spacing: 10) {
                        if let event = monitor?.event {
                            Text("Last alert · \(event.date.formatted())").font(.headline)
                            Text(event.explanation)
                        }
                        Text("Compares launch jobs, including standalone services, about every 15 minutes while idle. App Integrity is separate. Approve checks after quit separately under Malware Scan → Protection after quit.")
                        Text("First verified means earlier evidence was missing. Updates can change files or metadata. A change alone cannot identify malware. Use Rescan for current details.")
                        Text("The monitor never starts or disables a job. Notifications and Alert Inbox are optional.")
                    }.fixedSize(horizontal: false, vertical: true).padding(16).frame(width: 390)
                }
        }
        .font(.callout)
        .onAppear { maintenance.loadStartup() }
        .alert(monitor == nil ? "Monitor launch jobs?" : "Stop and forget launch checks?", isPresented: $confirming) {
            Button("Cancel", role: .cancel) {}
            if monitor == nil {
                Button("Allow Monitoring") { maintenance.setStartupMonitoring(true, workspace: workspace) }
            } else {
                Button("Stop and Forget", role: .destructive) { maintenance.setStartupMonitoring(false, workspace: workspace) }
            }
        } message: {
            if monitor == nil {
                Text("Compare launch agents and daemons while TidyBeacon is open. Keep local fingerprints of arguments, launch triggers and executable metadata. No commands or paths are saved. Checks after quit require separate approval.")
            } else {
                Text("Stops monitoring here and after quit. Clears its fingerprints and last alert details. The manual baseline, Inbox summaries and services stay in place.")
            }
        }
    }
}
