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
        let visible = report.entries.filter { matches($0) && (!changedOnly || baseline == nil || changes[$0.id] != nil) }
        let groups = Dictionary(grouping: visible, by: { $0.owner?.path ?? "" })
        let skipped = report.launch.skipped + report.skippedApps
        return VStack(alignment: .leading, spacing: 12) {
            comparison(report, baseline: baseline, count: changes.count)
            if !report.launch.warnings.isEmpty {
                Label(report.launch.warnings.joined(separator: " "), systemImage: "exclamationmark.triangle")
                    .fixedSize(horizontal: false, vertical: true)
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
                                row(entry, change: changes[entry.id])
                                Divider()
                            }
                        }
                    }.padding(.horizontal, 16)
                }.panel()
            }
            Text("\(visible.count) of \(report.entries.count) items · \(skipped) skipped or incomplete · Changes apply to future launches.")
                .font(.callout).foregroundStyle(.secondary)
        }
    }

    private func comparison(_ report: BackgroundItems, baseline: StartupReport.Baseline?, count: Int) -> some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                if let baseline {
                    Text("\(count) new or changed since \(baseline.date.formatted(date: .abbreviated, time: .shortened))").font(.headline)
                    if !baseline.includesComponents {
                        Text("Save again to include app components.").foregroundStyle(.secondary)
                    }
                    Toggle("Only new or changed", isOn: $changedOnly).toggleStyle(.checkbox)
                } else {
                    Text(saved.isEmpty ? "Spot new background items" : "Couldn’t read saved helper details").font(.headline)
                    Text("Save local fingerprints and the date for all listed items, including filtered results.")
                        .foregroundStyle(.secondary)
                }
            }.fixedSize(horizontal: false, vertical: true)
            Spacer()
            if !saved.isEmpty {
                Button("Forget") { saved = Data(); changedOnly = false }
                    .help("Forget the saved comparison. Helpers stay in place.").tint(.ocean)
            }
            Button(baseline == nil ? "Save Baseline" : "Mark All Reviewed") {
                guard let snapshot = report.baseline(), let data = try? JSONEncoder().encode(snapshot) else {
                    workspace.error = "Couldn’t save the helper comparison."
                    return
                }
                saved = data
                changedOnly = false
            }.disabled(!report.canSaveBaseline).tint(.ocean)
                .help(report.canSaveBaseline ? "Remember all listed items in this scan, including filtered results." :
                    "Saving requires readable startup folders with no skipped helpers and at most 2,000 entries.")
        }.font(.callout).padding(12).panel()
    }

    private func row(_ entry: BackgroundItems.Entry, change: StartupReport.Baseline.Change?) -> some View {
        let agent = entry.agent
        let status = agent?.enabled.map { $0 ? "Enabled" : "Disabled" } ?? (agent == nil ? "Installed" : "Setting unknown")
        let path = agent?.program ?? shortPath(entry.id)
        return HStack(spacing: 12) {
            Image(systemName: agent == nil ? "puzzlepiece.extension" : "gearshape.2")
                .font(.title2).foregroundStyle(Color.ocean).frame(width: 28)
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    if let change { Text(change.rawValue).font(.caption.bold()).foregroundStyle(.orange) }
                    Text(entry.label).font(.headline).lineLimit(1).truncationMode(.middle).help(entry.label)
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
