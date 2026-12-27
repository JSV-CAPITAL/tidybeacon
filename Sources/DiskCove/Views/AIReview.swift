import SwiftUI
import CoveCore

struct AIReview: View {
    let workspace: Workspace
    private enum Tab: String, CaseIterable {
        case models = "Local Models"
        case compare = "Compare Models"
        case assistants = "AI Assistants"
    }
    @State private var tab: Tab
    @State private var revision = 0

    init(workspace: Workspace) {
        self.workspace = workspace
        _tab = State(initialValue: workspace.showingAssistants ? .assistants : .models)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Picker("AI storage", selection: $tab) {
                    ForEach(Tab.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }.pickerStyle(.segmented).labelsHidden().fixedSize()
                Spacer()
                Button { revision += 1 } label: { Label("Rescan", systemImage: "arrow.clockwise") }
            }
            Text(explanation)
                .foregroundStyle(.secondary).lineSpacing(2).fixedSize(horizontal: false, vertical: true)
            if tab == .assistants {
                Inspection(title: "Checking assistant caches…", load: { [models = workspace.models, ignored = workspace.ignored] in
                    try models.assistantFiles(ignoring: ignored, isRunning: appIsRunning)
                }) { report in
                    if report.skipped > 0 {
                        Text("\(report.skipped) locations couldn’t be measured.").foregroundStyle(.secondary)
                    }
                    AssistantReview(workspace: workspace, items: report.items, protected: report.protected)
                }.id(revision)
            } else {
                modelReview
            }
        }
    }

    private var explanation: String {
        switch tab {
        case .models:
            "Review downloaded weights in the default Hugging Face and LM Studio folders. A model folder can include several revisions. Moving it to Trash takes it offline."
        case .compare:
            "Look for matching model names and sizes, or a repeated weight ID and size across Hugging Face downloads. Folders can still contain different files. Ollama tags may share data."
        case .assistants:
            "Review Codex, Claude, Cursor and Gemini caches unchanged for 30 days. Quit the assistant before cleanup. Logs and temporary folders can contain conversations and stay protected."
        }
    }

    private var modelReview: some View {
        Inspection(title: "Checking model folders…", load: { [models = workspace.models, ignored = workspace.ignored] in
            try models.scan(ignoring: ignored, isRunning: appIsRunning)
        }) { report in
            if tab == .models, let ollama = report.ollama {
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
            if tab == .compare {
                ModelComparison(report: report)
            } else if report.items.isEmpty {
                ContentUnavailableView("No model folders ready for cleanup", systemImage: "brain",
                    description: Text("Custom locations and unrecognized model layouts are excluded."))
            } else {
                AISelection(workspace: workspace, items: report.items, tool: .model)
            }
        }.id(revision)
    }
}

private struct ModelComparison: View {
    let report: AIReport
    @State private var matchesOnly = false

    var body: some View {
        let copies = report.possibleCopies
        let repeated = report.repeatedWeights
        let models = report.comparisons.filter { !matchesOnly || copies.contains($0.url) }
        if report.comparisons.isEmpty {
            ContentUnavailableView("No models to compare", systemImage: "brain",
                description: Text("Only recognized model folders and complete Ollama tags are included."))
        } else {
            HStack {
                Text("\(report.comparisons.count) models · \(copies.count) possible matches").font(.headline)
                Spacer()
                Toggle("Matches only", isOn: $matchesOnly).toggleStyle(.checkbox).disabled(copies.isEmpty)
            }
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(models) { model in
                        HStack(spacing: 12) {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(model.label).font(.headline).lineLimit(1).truncationMode(.middle)
                                HStack {
                                    Text("\(model.weightCount) weight file\(model.weightCount == 1 ? "" : "s")")
                                    if model.shared { Text("· Shared store") }
                                    if repeated.contains(model.url) {
                                        Label("Repeated weight ID", systemImage: "square.on.square").foregroundStyle(Color.ocean)
                                    } else if copies.contains(model.url) {
                                        Label("Possible copy", systemImage: "square.on.square").foregroundStyle(Color.ocean)
                                    }
                                }.font(.callout).foregroundStyle(.secondary)
                            }.help(model.url.path)
                            Spacer()
                            if let size = model.weightBytes { Text(bytes(size)).monospacedDigit() }
                            RevealButton(url: model.url)
                        }.padding(.horizontal, 16).frame(height: 64)
                        Divider().padding(.leading, 16)
                    }
                }
            }.panel().clipShape(RoundedRectangle(cornerRadius: 16))
        }
    }
}

private struct AssistantReview: View {
    let workspace: Workspace
    let items: [ToolItem]
    let protected: [ToolItem]
    @State private var showProtected = false

    var body: some View {
        if items.isEmpty && protected.isEmpty {
            ContentUnavailableView("No assistant caches found", systemImage: "tray",
                description: Text("Custom locations and ignored folders are excluded."))
        } else {
            if !items.isEmpty && !protected.isEmpty {
                Picker("Assistant files", selection: $showProtected) {
                    Text("Ready for review (\(items.count))").tag(false)
                    Text("Protected (\(protected.count))").tag(true)
                }.labelsHidden().fixedSize()
            }
            if items.isEmpty || showProtected {
                Label("Protected · Recent, active or unrecognized caches, logs and temporary files", systemImage: "lock")
                    .font(.callout).foregroundStyle(.secondary)
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(protected) { item in
                            HStack(spacing: 12) {
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(item.label).font(.headline)
                                    Text(shortPath(item.url)).foregroundStyle(.secondary).font(.callout)
                                        .lineLimit(1).truncationMode(.middle)
                                }.help(item.url.path)
                                Spacer()
                                if let size = item.bytes { Text(bytes(size)).monospacedDigit() }
                                IgnoreButton(workspace: workspace, url: item.url)
                                RevealButton(url: item.url)
                            }.padding(.horizontal, 16).frame(height: 64)
                            Divider().padding(.leading, 16)
                        }
                    }
                }.panel().clipShape(RoundedRectangle(cornerRadius: 16))
            } else {
                AISelection(workspace: workspace, items: items, tool: .assistant)
            }
        }
    }
}

private struct AISelection: View {
    let workspace: Workspace
    let items: [ToolItem]
    let tool: ItemInsight.Tool
    @State private var selection = Set<URL>()

    var body: some View {
        let selected = items.filter { selection.contains($0.url) }
        ToolList(workspace: workspace, items: items, tool: tool, selection: $selection)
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
