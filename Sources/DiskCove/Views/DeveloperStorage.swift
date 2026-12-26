import SwiftUI
import CoveCore

struct DeveloperStorage: View {
    @Bindable var workspace: Workspace
    @State private var revision = 0

    var body: some View {
        VStack(alignment: .leading, spacing: 17) {
            HStack {
                Picker("Developer storage", selection: $workspace.showingDocker) {
                    Text("Xcode").tag(false)
                    Text("Docker").tag(true)
                }.labelsHidden().pickerStyle(.segmented).frame(width: 260)
                Spacer()
                Button { revision += 1 } label: { Label("Rescan", systemImage: "arrow.clockwise") }
            }
            if workspace.showingDocker {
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
        ToolList(workspace: workspace, items: items, selection: $selected)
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
