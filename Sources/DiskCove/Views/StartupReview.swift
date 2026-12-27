import SwiftUI
import ServiceManagement
import CoveCore

struct StartupReview: View {
    let workspace: Workspace
    @State private var revision = 0
    @State private var query = ""
    @State private var editableOnly = false
    @State private var filter: CareTool?
    @AppStorage("reviewedHelpers") private var saved = Data()
    @State private var changedOnly = false

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text("Background helpers").font(.title2.bold())
                Spacer()
                Button("Login Items in Settings…") { SMAppService.openSystemSettingsLoginItems() }
                Button { revision += 1 } label: { Label("Rescan", systemImage: "arrow.clockwise") }
            }
            Text("Enabled helpers can load but may be idle. App names come from executable paths. Descriptions are based on labels and don’t verify publishers.")
                .foregroundStyle(.secondary).lineSpacing(2).fixedSize(horizontal: false, vertical: true)
            Inspection(title: "Checking startup settings…", load: { [startup = workspace.startup] in
                try startup.scan()
            }) { report in
                let baseline = try? JSONDecoder().decode(StartupReport.Baseline.self, from: saved)
                let changes = report.items.reduce(into: [URL: StartupReport.Baseline.Change]()) { result, item in
                    result[item.url] = baseline?.change(for: item)
                }
                comparison(report, baseline: baseline, count: changes.count)
                if !report.warnings.isEmpty {
                    Label(report.warnings.joined(separator: " "), systemImage: "exclamationmark.triangle")
                        .fixedSize(horizontal: false, vertical: true)
                }
                if report.items.isEmpty {
                    ContentUnavailableView("No readable startup items", systemImage: "power",
                        description: Text("TidyBeacon checks LaunchAgents in your Library and shared launch agents and daemons in /Library."))
                } else {
                    let editable = report.items.filter { $0.blocked == nil }
                    let visible = (editableOnly ? editable : report.items).filter { item in
                        if changedOnly && baseline != nil && changes[item.url] == nil { return false }
                        if let filter, !(item.enabled == true && item.source == .userAgent && item.needsReview == (filter == .startup)) { return false }
                        return query.isEmpty || item.label.localizedCaseInsensitiveContains(query)
                            || item.program?.localizedCaseInsensitiveContains(query) == true
                            || item.explanation?.localizedCaseInsensitiveContains(query) == true
                    }
                    HStack(spacing: 16) {
                        TextField("Search helpers or programs", text: $query)
                        Picker("Review", selection: $filter) {
                            Text("All helpers").tag(CareTool?.none)
                            Text("Needs review").tag(CareTool?.some(.startup))
                            Text("Other enabled user agents").tag(CareTool?.some(.agents))
                        }.labelsHidden().fixedSize()
                        Toggle("Editable only (\(editable.count))", isOn: $editableOnly)
                    }
                    if visible.isEmpty {
                        ContentUnavailableView("No matches", systemImage: "magnifyingglass",
                            description: Text("Clear your search or change the filters."))
                    } else {
                        let groups = Dictionary(grouping: visible) { $0.appContainer.map { $0 + ".app" } ?? "Other helpers" }
                        ScrollView {
                            LazyVStack(spacing: 0) {
                                ForEach(groups.keys.sorted(), id: \.self) { app in
                                    Text(app).font(.headline).foregroundStyle(Color.ocean)
                                        .frame(maxWidth: .infinity, alignment: .leading).padding(.top, 14)
                                    ForEach(groups[app] ?? []) { item in
                                        row(item, change: changes[item.url])
                                        Divider()
                                    }
                                }
                            }.padding(.horizontal, 16)
                        }.panel()
                    }
                }
                Text("\(report.items.count) \(report.items.count == 1 ? "helper" : "helpers") · \(report.skipped) skipped · Changes apply to future launches.")
                    .font(.callout).foregroundStyle(.secondary)
            }.id(revision)
            .onAppear { filter = workspace.reviewTool }
        }
    }

    private func comparison(_ report: StartupReport, baseline: StartupReport.Baseline?, count: Int) -> some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                if let baseline {
                    Text("\(count) new or changed since \(baseline.date.formatted(date: .abbreviated, time: .shortened))").font(.headline)
                    Toggle("Only new or changed", isOn: $changedOnly).toggleStyle(.checkbox)
                } else {
                    Text(saved.isEmpty ? "Spot new helpers" : "Couldn’t read saved helper details").font(.headline)
                    Text("Compare future scans with this list. Only fingerprints and the date are saved locally.")
                        .foregroundStyle(.secondary)
                }
            }.fixedSize(horizontal: false, vertical: true)
            Spacer()
            if !saved.isEmpty {
                Button("Forget") { saved = Data(); changedOnly = false }
                    .help("Forget the saved comparison. Helpers stay in place.")
            }
            Button(baseline == nil ? "Save Baseline" : "Mark All Reviewed") {
                guard let snapshot = report.baseline(), let data = try? JSONEncoder().encode(snapshot) else {
                    workspace.error = "Couldn’t save the helper comparison."
                    return
                }
                saved = data
                changedOnly = false
            }.disabled(!report.canSaveBaseline)
                .help(report.canSaveBaseline ? "Remember all helpers in this scan, including filtered results." :
                    "Saving requires a readable list with no skipped helpers and at most 2,000 entries.")
        }.font(.callout).padding(12).panel()
    }

    private func row(_ item: StartupItem, change: StartupReport.Baseline.Change?) -> some View {
        let active = item.enabled == true
        let status = item.enabled == nil ? "Unknown" : active ? "Enabled" : "Disabled"
        return HStack(spacing: 12) {
            Image(systemName: item.source == .userAgent ? "person.crop.circle" : "gearshape.2")
                .font(.title2).foregroundStyle(item.blocked == nil ? Color.ocean : .secondary).frame(width: 28)
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    if let change { Text(change.rawValue).font(.caption.bold()).foregroundStyle(.orange) }
                    Text(item.label).font(.headline).lineLimit(1).truncationMode(.middle).help(item.label)
                }
                if let explanation = item.explanation {
                    Text(explanation).font(.callout).fixedSize(horizontal: false, vertical: true)
                }
                let path = item.program ?? shortPath(item.url)
                Text(path).font(.callout).lineLimit(1).truncationMode(.middle).help(path).textSelection(.enabled)
                Text("\(item.source.rawValue) · \(status)").font(.caption).foregroundStyle(.secondary)
                if item.needsReview {
                    Text("Check this helper’s identity and permissions.").font(.caption).foregroundStyle(.orange)
                }
            }
            Spacer()
            if let reason = item.blocked {
                Label("Read-only", systemImage: "lock").font(.callout).foregroundStyle(.secondary)
                    .help(reason).accessibilityHint(reason)
            } else if let enabled = item.enabled {
                Button(enabled ? "Disable…" : "Enable…") {
                    workspace.toolRequest = ToolRequest(action: .startup(item, enabled: !enabled))
                }.disabled(workspace.locked).accessibilityHint(item.label)
            }
            RevealButton(url: item.url)
        }.padding(.vertical, 12)
    }
}
