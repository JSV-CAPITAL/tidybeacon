import SwiftUI
import CoveCore

struct LeftoverReview: View {
    let workspace: Workspace
    @State private var recent = true
    @State private var revision = 0
    @State private var selected = Set<URL>()
    @State private var showUnconfirmed = false

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            let watch = workspace.removals
            HStack {
                Text("Possible app leftovers").font(.title2.bold())
                Spacer()
                WatchToggle(watch: watch)
            }
            if let problem = watch.problem {
                Label(problem, systemImage: "exclamationmark.triangle").foregroundStyle(.secondary)
            }
            if let removal = watch.pending.first {
                HStack {
                    Picker("Review", selection: $recent) {
                        Text("Recently removed (\(watch.pending.count))").tag(true)
                        Text("Older leftovers").tag(false)
                    }.pickerStyle(.segmented).labelsHidden().fixedSize()
                    Spacer()
                    if recent {
                        Button("Dismiss \(removal.app.name)") { watch.dismiss(removal) }
                            .lineLimit(1).truncationMode(.middle)
                    }
                }
                if recent {
                    Inspection(title: "Verifying the app in Trash…", load: {
                        [apps = workspace.applications, ignored = workspace.ignored] in
                        try apps.prepare(removal, ignoring: ignored)
                    }) { app in
                        AppReview(workspace: workspace, apps: [app])
                    }.id(removal.id)
                } else { older }
            } else { older }
        }
    }

    private var older: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Cleanup requires two or more matching locations unchanged for 30 days. Copies of the app elsewhere may still use them.")
                    .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                Spacer()
                Button {
                    selected.removeAll()
                    showUnconfirmed = false
                    revision += 1
                } label: { Label("Rescan", systemImage: "arrow.clockwise") }
            }
            Inspection(title: "Checking app ownership and file ages…", load: { [scanner = workspace.leftovers, ignored = workspace.ignored] in
                try scanner.review(ignoring: ignored, isKnown: appIsKnown)
            }) { result in
                if !result.unconfirmed.isEmpty {
                    Picker("Ownership evidence", selection: $showUnconfirmed) {
                        Text("Eligible (\(result.items.count))").tag(false)
                        Text("Read-only (\(result.unconfirmed.count))").tag(true)
                    }.pickerStyle(.segmented).labelsHidden().fixedSize()
                }
                if showUnconfirmed && !result.unconfirmed.isEmpty {
                    Label("A single location or named cache cannot establish ownership. These files stay protected.", systemImage: "lock")
                        .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    ScrollView {
                        LazyVStack(spacing: 0) {
                            ForEach(result.unconfirmed, id: \.self) { url in
                                HStack {
                                    Text(shortPath(url)).lineLimit(1).truncationMode(.middle).help(url.path)
                                    Spacer()
                                    RevealButton(url: url)
                                }.padding(.vertical, 9)
                                Divider()
                            }
                        }.padding(.horizontal, 15)
                    }.panel()
                } else if result.items.isEmpty {
                    ContentUnavailableView("No leftovers eligible for cleanup", systemImage: "checkmark.circle",
                        description: Text("Unknown support files and sandbox containers stay protected."))
                } else {
                    ToolList(workspace: workspace, items: result.items, tool: .leftover, selection: $selected)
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
