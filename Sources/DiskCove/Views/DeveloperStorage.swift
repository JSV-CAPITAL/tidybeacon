import SwiftUI
import CoveCore

struct DeveloperStorage: View {
    private enum Tab { case xcode, docker, environments }
    @Bindable var workspace: Workspace
    let trends: StorageTrends
    @State private var revision = 0
    @State private var project: URL?

    var body: some View {
        VStack(alignment: .leading, spacing: 17) {
            HStack {
                Picker("Developer storage", selection: Binding<Tab>(get: {
                    workspace.showingEnvironments ? .environments : workspace.showingDocker ? .docker : .xcode
                }, set: { tab in
                    workspace.showingEnvironments = tab == .environments
                    workspace.showingDocker = tab == .docker
                })) {
                    Text("Xcode").tag(Tab.xcode)
                    Text("Docker").tag(Tab.docker)
                    Text("Environments").tag(Tab.environments)
                }.labelsHidden().pickerStyle(.segmented).fixedSize()
                Spacer()
                Button { revision += 1 } label: { Label("Rescan", systemImage: "arrow.clockwise") }
            }
            if workspace.showingEnvironments {
                environmentReview
            } else if workspace.showingDocker {
                description("shippingbox.fill", "Docker build cache",
                    "Local Docker Desktop only. Review unused build cache older than seven days. Images, volumes and containers stay in place.")
                Inspection(title: "Reading local build cache…", load: { [engine = workspace.docker] in
                    try engine.scan()
                }) { report in
                    DockerReview(workspace: workspace, report: report)
                }.id(revision)
            } else {
                description("hammer.fill", "Xcode DerivedData",
                    "Build products, intermediates, indexes, logs and module caches with no writes for seven days. Archives, source packages and simulators stay in place.")
                Inspection(title: "Checking generated Xcode folders…", load: { [xcode = workspace.xcode, smart = workspace.smart, ignored = workspace.ignored, revision] in
                    if revision == 0, let smart { return (items: smart.xcode, skipped: smart.xcodeSkipped) }
                    return try xcode.scan(ignoring: ignored)
                }) { result in
                    if revision == 0, let scan = workspace.smart {
                        Text("Smart Scan · \(scan.date.formatted())").font(.callout).foregroundStyle(.secondary)
                    }
                    if result.skipped > 0 {
                        Label("\(result.skipped) inaccessible or protected folders skipped.", systemImage: "info.circle")
                    }
                    if result.items.isEmpty {
                        ContentUnavailableView("No eligible Xcode folders", systemImage: "folder.badge.checkmark",
                            description: Text("Checked the default DerivedData location in your Library."))
                    } else {
                        XcodeReview(workspace: workspace, items: result.items)
                    }
                }.id(revision)
            }
        }
    }

    private var environmentReview: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label(project?.lastPathComponent ?? "Local environments", systemImage: "lock")
                    .font(.title3.bold()).lineLimit(1).truncationMode(.middle)
                Spacer()
                if project != nil { Button("All Environments") { project = nil; revision += 1 } }
                Button("Choose Project…") {
                    let panel = NSOpenPanel()
                    panel.canChooseFiles = false
                    panel.canChooseDirectories = true
                    panel.message = "Choose a project folder in your home directory to measure build outputs, dependencies and test results."
                    if panel.runModal() == .OK, let url = panel.url { project = url; revision += 1 }
                }
            }
            Text(project == nil
                 ? "Review Docker Desktop, Colima and Lima disks, Codex worktrees and test runs. TidyBeacon shows allocated space. A stopped owner doesn’t prove a run is safe to remove."
                 : "Review build outputs, worktrees and dependency folders at the top of this project. Manage them with the project’s own tools.")
                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if project == nil {
                EnvironmentTrackingControls(trends: trends, controls: true)
            }
            Inspection(title: "Measuring protected storage…", load: { [advanced = workspace.advanced, ignored = workspace.ignored, project] in
                try advanced.environments(project: project, ignoring: ignored)
            }) { report in
                let stale = report.items.filter(\.needsReview)
                if !stale.isEmpty {
                    Label("Review in the harness · \(bytes(stale.reduce(0) { $0 + $1.bytes })) in runs over two hours old with no live owner PID.",
                          systemImage: "clock.badge.exclamationmark")
                        .foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
                }
                if report.skipped > 0 {
                    Label("\(report.skipped) inaccessible or incomplete locations skipped.", systemImage: "info.circle")
                        .foregroundStyle(.secondary)
                }
                if report.items.isEmpty {
                    ContentUnavailableView("No measured environments", systemImage: "externaldrive",
                        description: Text("Only known locations with allocated data are included."))
                } else {
                    ScrollView {
                        LazyVStack(spacing: 0) {
                            ForEach(report.items) { entry in
                                HStack(spacing: 10) {
                                    VStack(alignment: .leading, spacing: 4) {
                                        Text(entry.name).font(.headline)
                                        Text(entry.detail).foregroundColor(entry.needsReview ? .orange : .secondary)
                                        Text(shortPath(entry.url)).font(.callout).foregroundStyle(.secondary).help(entry.url.path)
                                    }.lineLimit(1).truncationMode(.middle)
                                    Spacer()
                                    Text(bytes(entry.bytes)).monospacedDigit().fixedSize()
                                    RevealButton(url: entry.url)
                                }.padding(.vertical, 12)
                                Divider()
                            }
                        }.padding(.horizontal, 16)
                    }.panel()
                }
                HStack {
                    Text("Read-only · No files moved or environments started.").foregroundStyle(.secondary)
                    Spacer()
                    Button("Review Build Caches") { workspace.page = .advanced }
                }
            }.id(revision)
        }
    }

    private func description(_ icon: String, _ title: String, _ detail: String) -> some View {
        HStack(spacing: 16) {
            Image(systemName: icon).font(.system(size: 24)).foregroundStyle(Color.ocean)
                .frame(width: 50, height: 50).background(Color.ocean.opacity(0.12), in: RoundedRectangle(cornerRadius: 12))
            VStack(alignment: .leading, spacing: 6) {
                Text(title).font(.title3.bold())
                Text(detail).foregroundStyle(.secondary).lineSpacing(2).fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }.padding(18).panel()
    }
}

private struct XcodeReview: View {
    let workspace: Workspace
    let items: [ToolItem]
    @State private var selected = Set<URL>()

    var body: some View {
        let picked = items.filter { selected.contains($0.url) }
        ToolList(workspace: workspace, items: items, tool: .xcode, selection: $selected)
        HStack {
            VStack(alignment: .leading, spacing: 4) {
                Text("\(picked.count) selected · \(bytes(picked.reduce(0) { $0 + ($1.bytes ?? 0) }))").font(.headline)
                Text("Quit Xcode and finish builds before cleanup.").foregroundStyle(.secondary)
            }
            Spacer()
            Button("Clear") { selected.removeAll() }.disabled(selected.isEmpty)
            Button("Review Selection…") {
                workspace.toolRequest = ToolRequest(action: .xcode(picked))
            }.buttonStyle(.borderedProminent).controlSize(.large).disabled(picked.isEmpty || workspace.locked)
        }
    }
}

private struct DockerReview: View {
    let workspace: Workspace
    let report: DockerReport
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            LabeledContent("Total build cache", value: bytes(report.total))
            Divider()
            LabeledContent("Eligible records", value: report.count.formatted())
            LabeledContent("Estimated cleanup", value: bytes(report.bytes)).font(.title3.bold())
            Text("Docker reports space inside its virtual disk. Free space on your Mac may change by a different amount.")
                .foregroundStyle(.secondary)
            Divider()
            HStack {
                Label(report.count == 0 ? "No eligible records" : "Pruning bypasses Trash", systemImage: "info.circle")
                Spacer()
                Button("Review Prune…") {
                    workspace.toolRequest = ToolRequest(action: .docker(report))
                }.buttonStyle(.borderedProminent).controlSize(.large).disabled(report.count == 0 || workspace.locked)
            }
        }.padding(20).panel()
    }
}
