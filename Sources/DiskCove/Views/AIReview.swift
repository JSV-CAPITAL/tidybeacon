import SwiftUI
import CoveCore

struct AIReview: View {
    let workspace: Workspace
    @State private var revision = 0

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text("Local models").font(.title2.bold())
                Spacer()
                Button { revision += 1 } label: { Label("Rescan", systemImage: "arrow.clockwise") }
            }
            Text("Review downloaded weights in the default Hugging Face and LM Studio folders. A model folder can include several revisions. Moving it to Trash takes it offline.")
                .foregroundStyle(.secondary).lineSpacing(2).fixedSize(horizontal: false, vertical: true)
            Inspection(title: "Checking model folders…", load: { [models = workspace.models, ignored = workspace.ignored] in
                try models.scan(ignoring: ignored, isRunning: appIsRunning)
            }) { report in
                if let ollama = report.ollama {
                    HStack(spacing: 14) {
                        Image(systemName: "shippingbox").font(.title2).foregroundStyle(Color.ocean)
                        VStack(alignment: .leading, spacing: 4) {
                            Text("Ollama · Shared storage").font(.headline)
                            Text("Models can share files. Manage them in Ollama.")
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        if let size = ollama.bytes { Text(bytes(size)).monospacedDigit() }
                        RevealButton(url: ollama.url)
                    }.padding(16).panel()
                }
                if report.running {
                    Label("Quit LM Studio and rescan to include its models.", systemImage: "pause.circle")
                }
                if report.skipped > 0 {
                    Label("\(report.skipped) unsupported, incomplete or protected locations skipped.", systemImage: "info.circle")
                        .foregroundStyle(.secondary)
                }
                if report.items.isEmpty {
                    ContentUnavailableView("No model folders ready for cleanup", systemImage: "brain",
                        description: Text("Custom locations and unrecognized model layouts are excluded."))
                } else {
                    ModelSelection(workspace: workspace, items: report.items)
                }
            }.id(revision)
        }
    }
}

private struct ModelSelection: View {
    let workspace: Workspace
    let items: [ToolItem]
    @State private var selection = Set<URL>()

    var body: some View {
        let selected = items.filter { selection.contains($0.url) }
        ToolList(workspace: workspace, items: items, selection: $selection)
        HStack {
            VStack(alignment: .leading, spacing: 4) {
                Text("\(selected.count) selected · \(bytes(selected.reduce(0) { $0 + ($1.bytes ?? 0) }))").font(.headline)
                Text("\(bytes(items.reduce(0) { $0 + ($1.bytes ?? 0) })) available for review").foregroundStyle(.secondary)
            }
            Spacer()
            Button("Clear") { selection.removeAll() }.disabled(selection.isEmpty)
            Button("Review Selection…") {
                workspace.toolRequest = ToolRequest(action: .ai(selected))
            }.buttonStyle(.borderedProminent).controlSize(.large).disabled(selection.isEmpty || workspace.locked)
        }
    }
}
