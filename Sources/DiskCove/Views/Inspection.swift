import SwiftUI
import CoveCore

struct Inspection<Value: Sendable, Content: View>: View {
    let title: String
    let load: @Sendable () throws -> Value
    @ViewBuilder let content: (Value) -> Content
    @State private var result: Result<Value, Error>?
    @State private var cancelled = false
    @State private var revision = 0
    @State private var started = Date()

    var body: some View {
        switch result {
        case .success(let value): content(value)
        case .failure(let error):
            ContentUnavailableView {
                Label("Couldn’t finish the scan", systemImage: "exclamationmark.triangle")
            } description: {
                Text(error.localizedDescription)
            } actions: {
                Button("Try Again") { result = nil; revision += 1 }
            }
        case nil:
            if cancelled {
                ContentUnavailableView {
                    Label("Scan cancelled", systemImage: "pause.circle")
                } actions: { Button("Scan Again") { cancelled = false; revision += 1 } }
            } else {
                VStack(spacing: 16) {
                    ProgressView(title)
                    Label { Text(started, style: .timer).monospacedDigit().fixedSize() } icon: { Image(systemName: "timer") }
                        .foregroundStyle(.secondary).accessibilityLabel("Elapsed time \(Text(started, style: .timer))")
                    Button("Cancel") { cancelled = true }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .task(id: revision) {
                    started = .now
                    let task = Task.detached(priority: .userInitiated, operation: load)
                    let response = await withTaskCancellationHandler {
                        await task.result
                    } onCancel: { task.cancel() }
                    if !Task.isCancelled { result = response }
                }
            }
        }
    }
}

struct ToolList: View {
    let workspace: Workspace
    let items: [ToolItem]
    let tool: ItemInsight.Tool
    @Binding var selection: Set<URL>

    var body: some View {
        ScrollView {
            LazyVStack(spacing: 0) {
                ForEach(items) { item in
                    HStack(spacing: 12) {
                        Toggle(isOn: Binding(get: { selection.contains(item.url) }, set: { enabled in
                            if enabled { selection.insert(item.url) } else { selection.remove(item.url) }
                        })) {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(item.label).font(.headline).lineLimit(1).truncationMode(.middle)
                                Text(shortPath(item.url)).foregroundStyle(.secondary).font(.callout)
                                    .lineLimit(1).truncationMode(.middle)
                            }.help(item.url.path)
                        }.toggleStyle(.checkbox)
                        Spacer()
                        Text(item.modified.formatted(date: .abbreviated, time: .omitted)).foregroundStyle(.secondary)
                        if let size = item.bytes { Text(bytes(size)).monospacedDigit().frame(minWidth: 68, alignment: .trailing) }
                        IgnoreButton(workspace: workspace, url: item.url)
                        InsightButton(url: item.url) { .tool(item, in: tool) }
                        RevealButton(url: item.url)
                    }.padding(.horizontal, 16).frame(height: 64)
                    Divider().padding(.leading, 16)
                }
            }
        }.panel().clipShape(RoundedRectangle(cornerRadius: 16))
    }
}
