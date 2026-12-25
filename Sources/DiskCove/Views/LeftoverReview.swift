import SwiftUI
import CoveCore

struct LeftoverReview: View {
    let workspace: Workspace
    @State private var revision = 0
    @State private var selected = Set<URL>()

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text("Possible app leftovers").font(.title2.bold())
                Spacer()
                Button {
                    selected.removeAll()
                    revision += 1
                } label: { Label("Rescan", systemImage: "arrow.clockwise") }
            }
            Text("Matching caches, logs or preferences in at least two locations, with no changes for 30 days. DiskCove checks for installed and running apps. Apps stored elsewhere may still use these files.")
                .foregroundStyle(.secondary).lineSpacing(2).fixedSize(horizontal: false, vertical: true)
            Inspection(title: "Checking app ownership and file ages…", load: { [scanner = workspace.leftovers, ignored = workspace.ignored] in
                try scanner.scan(ignoring: ignored, isKnown: appIsKnown)
            }) { result in
                if result.items.isEmpty {
                    ContentUnavailableView("No matching leftovers", systemImage: "checkmark.circle",
                        description: Text("No files met all the checks. Application Support and sandbox containers are excluded."))
                } else {
                    ToolList(workspace: workspace, items: result.items, selection: $selected)
                    let picked = result.items.filter { selected.contains($0.url) }
                    HStack {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("\(picked.count) selected · \(bytes(picked.reduce(0) { $0 + ($1.bytes ?? 0) }))").font(.headline)
                            Text("Preferences may contain settings you want to keep.").font(.callout).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("Clear") { selected.removeAll() }.disabled(selected.isEmpty)
                        Button("Review Selection…") {
                            workspace.toolRequest = ToolRequest(action: .leftovers(picked))
                        }.buttonStyle(.borderedProminent).controlSize(.large).disabled(picked.isEmpty || workspace.locked)
                    }
                }
                if result.skipped > 0 {
                    Text("Skipped \(result.skipped.formatted()) recent or uncertain app identifiers.")
                        .foregroundStyle(.secondary).font(.callout)
                }
            }.id(revision)
        }
    }
}
