import SwiftUI
import ServiceManagement
import CoveCore

struct StartupReview: View {
    let workspace: Workspace
    @State private var revision = 0
    @State private var query = ""
    @State private var editableOnly = false
    @State private var filter: CareTool?

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text("Background helpers").font(.title2.bold())
                Spacer()
                Button("Login Items in Settings…") { SMAppService.openSystemSettingsLoginItems() }
                Button { revision += 1 } label: { Label("Rescan", systemImage: "arrow.clockwise") }
            }
            Text("Enabled means the launch settings allow a helper to load. It may be idle or restricted by macOS. Manage login apps and background permissions in System Settings.")
                .foregroundStyle(.secondary).lineSpacing(2).fixedSize(horizontal: false, vertical: true)
            Inspection(title: "Checking startup settings…", load: { [startup = workspace.startup] in
                try startup.scan()
            }) { report in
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
                        if let filter, !(item.enabled == true && item.source == .userAgent && item.needsReview == (filter == .startup)) { return false }
                        return query.isEmpty || item.label.localizedCaseInsensitiveContains(query)
                            || item.program?.localizedCaseInsensitiveContains(query) == true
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
                            description: Text("Clear the search or include read-only items."))
                    } else {
                        ScrollView {
                            LazyVStack(spacing: 0) {
                                ForEach(visible) { item in
                                    row(item)
                                    Divider()
                                }
                            }.padding(.horizontal, 16)
                        }.panel()
                    }
                }
                Text("\(report.items.count) helpers · \(report.skipped) skipped · Changes apply to future launches.")
                    .font(.callout).foregroundStyle(.secondary)
            }.id(revision)
            .onAppear { filter = workspace.reviewTool }
        }
    }

    private func row(_ item: StartupItem) -> some View {
        let active = item.enabled == true
        let status = item.enabled == nil ? "Unknown" : active ? "Enabled" : "Disabled"
        return HStack(spacing: 12) {
            Image(systemName: item.source == .userAgent ? "person.crop.circle" : "gearshape.2")
                .font(.title2).foregroundStyle(item.blocked == nil ? Color.ocean : .secondary).frame(width: 28)
            VStack(alignment: .leading, spacing: 4) {
                Text(item.label).font(.headline).lineLimit(1).truncationMode(.middle).help(item.label)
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
