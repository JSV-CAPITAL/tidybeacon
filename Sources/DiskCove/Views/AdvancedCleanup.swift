import SwiftUI
import CoveCore

struct AdvancedCleanup: View {
    let workspace: Workspace
    @State private var revision = 0

    var body: some View {
        if revision == 0 {
            VStack(spacing: 18) {
                Image(systemName: "shippingbox").font(.system(size: 40)).foregroundStyle(Color.ocean)
                    .frame(width: 86, height: 86).background(Color.ocean.opacity(0.10), in: RoundedRectangle(cornerRadius: 24))
                Text("Review app, developer and device storage").font(.title.bold())
                Text("Find older desktop app caches, package downloads, build caches and diagnostic reports. Backups, archives, shared stores and Xcode device data stay protected.")
                    .font(.system(size: 14)).foregroundStyle(.secondary)
                Text("This local scan may ask for access to Downloads or backups. It queries Xcode for simulators and runtimes when available.")
                    .foregroundStyle(.secondary)
                Button("Scan Advanced Storage") { revision += 1 }
                    .buttonStyle(.borderedProminent).controlSize(.large).disabled(workspace.locked)
            }
            .lineSpacing(3).multilineTextAlignment(.center).frame(maxWidth: 460)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            Inspection(title: "Checking package caches, device data and installers…",
                       load: { [advanced = workspace.advanced, ignored = workspace.ignored] in
                try advanced.scan(ignoring: ignored, isRunning: appIsRunning)
            }) { report in
                AdvancedReview(workspace: workspace, report: report) { revision += 1 }
            }.id(revision)
        }
    }
}

private struct AdvancedReview: View {
    let workspace: Workspace
    let report: AdvancedStorage.Report
    let rescan: () -> Void
    @State private var managed = false
    @State private var selection = Set<URL>()

    var body: some View {
        let items = report.entries.compactMap(\.selection)
        let protectedCount = report.entries.count - items.count
        let selected = items.filter { selection.contains($0.url) }
        let groups = Dictionary(grouping: report.entries.filter { ($0.selection == nil) == managed }, by: \.kind)
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Picker("Storage review", selection: $managed) {
                    Text("Cleanup (\(items.count))").tag(false)
                    Text("Protected (\(protectedCount))").tag(true)
                }.labelsHidden().pickerStyle(.segmented).frame(width: 310)
                Spacer()
                Button(action: rescan) { Label("Rescan", systemImage: "arrow.clockwise") }
                    .disabled(workspace.locked)
            }
            Label(managed ? "Manage these items in their original apps. DiskCove won’t move them."
                          : "Review generated files and incomplete downloads unchanged for at least 30 days.",
                  systemImage: managed ? "lock" : "clock").foregroundStyle(.secondary)
            if report.skipped > 0 {
                Label("\(report.skipped) protected or inaccessible locations skipped.", systemImage: "info.circle")
                    .font(.callout).foregroundStyle(.secondary)
            }
            if report.simulatorUnavailable {
                Label("Simulator inventory unavailable. Check the selected Xcode installation.", systemImage: "info.circle")
                    .font(.callout).foregroundStyle(.secondary)
            }
            if groups.isEmpty {
                ContentUnavailableView(managed ? "No managed data found" : "Nothing eligible for cleanup",
                    systemImage: managed ? "lock" : "checkmark.circle",
                    description: Text("Only recognized items in standard locations are included."))
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(AdvancedStorage.Kind.allCases, id: \.self) { kind in
                            if let entries = groups[kind] {
                                VStack(alignment: .leading, spacing: 5) {
                                    Text(kind.rawValue).font(.title3.bold())
                                    Text(kind.guidance).font(.callout).foregroundStyle(.secondary)
                                        .fixedSize(horizontal: false, vertical: true)
                                }.padding(.top, 16).padding(.bottom, 6)
                                ForEach(entries) { entry in
                                    row(entry)
                                    Divider()
                                }
                            }
                        }
                    }.padding(.horizontal, 16).padding(.bottom, 8)
                }.panel()
            }
            if managed {
                if let xcode = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.dt.Xcode") {
                    Button("Open Xcode") {
                        if !NSWorkspace.shared.open(xcode) { workspace.error = "Couldn’t open Xcode." }
                    }
                }
            } else {
                HStack {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("\(selected.count) selected · \(bytes(selected.reduce(0) { $0 + ($1.bytes ?? 0) })) on disk").font(.headline)
                        Text("Quit affected apps and finish builds and downloads.").foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("Clear") { selection.removeAll() }.disabled(selected.isEmpty)
                    Button("Review Selection…") {
                        workspace.toolRequest = ToolRequest(action: .advanced(selected))
                    }.buttonStyle(.borderedProminent).controlSize(.large).disabled(selected.isEmpty || workspace.locked)
                }
            }
        }
        .onAppear { managed = items.isEmpty && protectedCount > 0 }
    }

    private func row(_ entry: AdvancedStorage.Entry) -> some View {
        HStack(spacing: 12) {
            if let item = entry.selection {
                Toggle("Select \(entry.name)", isOn: Binding(get: { selection.contains(item.url) }, set: { selected in
                    if selected { selection.insert(item.url) } else { selection.remove(item.url) }
                })).toggleStyle(.checkbox).labelsHidden()
            } else {
                Image(systemName: "lock").foregroundStyle(.secondary).accessibilityLabel("Protected")
            }
            VStack(alignment: .leading, spacing: 4) {
                Text(entry.name).font(.headline)
                if let url = entry.url {
                    Text(shortPath(url)).font(.callout).foregroundStyle(.secondary).help(url.path)
                }
            }.lineLimit(1).truncationMode(.middle)
            Spacer()
            if let date = entry.modified {
                Text(date.formatted(date: .abbreviated, time: .omitted)).font(.callout).foregroundStyle(.secondary)
            }
            Text(entry.bytes.map(bytes) ?? "Size unknown").monospacedDigit().fixedSize()
            if let url = entry.url {
                if entry.selection != nil { IgnoreButton(workspace: workspace, url: url) }
                RevealButton(url: url)
            }
        }.padding(.vertical, 10)
    }
}

extension AdvancedStorage.Kind {
    var guidance: String {
        switch self {
        case .homebrew: "Cached package downloads. A later install or reinstall may need internet access."
        case .npm: "npm rebuilds this download cache. Offline installs can fail until it refills."
        case .yarn: "Global package downloads. Yarn may need to fetch dependencies again."
        case .pnpm: "Registry metadata only. Later package lookups may need internet access."
        case .pip: "pip rebuilds these cached responses. The next install may download packages again."
        case .go: "Generated cache entries only. Finish Go builds first. The next build may be slower."
        case .gradle: "Local build outputs. Finish Gradle tasks first. The next build may need to run more tasks."
        case .cargo: "Downloaded crates from the default registry. Offline builds may need the cached packages."
        case .partial: "Gradle temporary files. A later build may need to start a download again."
        case .diagnostics: "Older crash, resource and hang reports. Keep reports you need for troubleshooting."
        case .app: "Generated Slack, VS Code, Discord and Obsidian caches. Quit the app first. It may load more slowly next time."
        case .installer: "Partial downloads may still be resumable. Moving one can force a fresh download."
        case .store: "Projects can share these files. Use pnpm’s store management tools to prune unused packages."
        case .backup: "Dates come from backup metadata when available. A backup may be the only copy. Use Manage Backups in Finder."
        case .archive: "Keep releases and debug symbols for crash reports. Review builds in Xcode’s Organizer."
        case .support: "Xcode may need these files to debug a connected device. Check the device version in Finder first."
        case .simulator: "These devices are unavailable to the selected Xcode. Reinstall the runtime or review them in Devices and Simulators."
        case .inactive: "Last boot dates come from Xcode. These stopped devices can contain unique test data. Review in Devices and Simulators."
        case .runtime: "A newer runtime for this platform is installed. Review older test targets and disk usage in Xcode Settings."
        }
    }
}
