import CoveCore
import SwiftUI

struct EnvironmentTrackingControls: View {
    let trends: StorageTrends
    var controls = false
    @State private var confirming = false

    var body: some View {
        let managed = TrackedFolder.presets.filter(\.managed)
        let watched = managed.filter(trends.watching.contains)
        VStack(alignment: .leading, spacing: 7) {
            HStack {
                Toggle("Track individual disks, runs and worktrees", isOn: Binding(
                    get: { trends.includeResources },
                    set: { if $0 { trends.setResourceTracking(true) } else { confirming = true } }
                )).toggleStyle(.checkbox)
                    .disabled(!trends.includeResources && (!trends.recording || watched.isEmpty))
                if controls {
                    Spacer()
                    Menu("Track Folders") {
                        ForEach(managed, id: \.self) { folder in
                            Toggle(folder.name, isOn: Binding(get: { trends.watching.contains(folder) },
                                set: { trends.setWatching(folder, enabled: $0) }))
                        }
                    }.fixedSize().disabled(!trends.recording)
                    Button(trends.measuring ? "Measuring…" : "Measure Now") { trends.measureFolders() }
                        .disabled(!trends.recording || watched.isEmpty || trends.measuring || trends.investigating != nil)
                }
            }
            if !trends.recording {
                Text("Recording paused. Enable Record history in System Monitor → Storage to take new readings.")
            } else {
                Text("Choose developer folders to track. Individual tracking saves names, identities and allocated sizes on this Mac for up to seven days. Turning it off clears these details.")
            }
            if controls {
                if let problem = trends.warning ?? trends.folderWarning {
                    Text(problem).foregroundStyle(.orange)
                }
                if trends.includeResources {
                    ViewThatFits(in: .horizontal) {
                        HStack { buttons(watched) }
                        VStack(alignment: .leading) { buttons(watched) }
                    }
                }
            }
        }
        .font(.callout).fixedSize(horizontal: false, vertical: true)
        .disabled(trends.clearing)
        .confirmationDialog("Stop individual tracking and clear saved details?", isPresented: $confirming,
                            titleVisibility: .visible) {
            Button("Stop and Clear Details", role: .destructive) { trends.setResourceTracking(false) }
            Button("Cancel", role: .cancel) {}
        } message: { Text("Folder totals and all files stay in place.") }
    }

    @ViewBuilder private func buttons(_ folders: [TrackedFolder]) -> some View {
        ForEach(folders, id: \.self) { folder in
            EnvironmentGrowthButton(trends: trends, folder: folder, label: folder.name)
        }
    }
}

struct EnvironmentGrowthButton: View {
    let trends: StorageTrends
    let folder: TrackedFolder
    var from: Date?
    var to: Date?
    var label = "What Grew?"
    @State private var showing = false
    @Environment(Workspace.self) private var workspace

    var body: some View {
        Button(label) { showing = true }
            .disabled(workspace.locked)
            .accessibilityLabel("Review individual changes in \(folder.name)")
            .sheet(isPresented: $showing) {
                VStack(alignment: .leading, spacing: 14) {
                    HStack {
                        Label(folder.name, systemImage: "chart.line.uptrend.xyaxis").font(.title2.bold())
                        Spacer()
                        Button("Done") { showing = false }.keyboardShortcut(.defaultAction)
                    }
                    if trends.unavailable.contains(folder) || workspace.ignored.overlaps(folder.location(in: trends.home)) {
                        ContentUnavailableView("Folder unavailable", systemImage: "lock",
                            description: Text("Check access and the Ignore List, then measure again."))
                    } else if trends.includeResources, trends.watching.contains(folder),
                              let report = trends.history.environmentGrowth(folder, from: from, to: to) {
                        EnvironmentChanges(report: report, home: trends.home, rules: workspace.ignored)
                    } else {
                        ContentUnavailableView("No individual reading for this period", systemImage: "clock",
                            description: Text("Measure the tracked folder twice to compare sizes. Details expire after seven days and are limited for large inventories."))
                    }
                }.padding(22).frame(width: 650, height: 530)
            }
    }
}

private struct EnvironmentChanges: View {
    let report: EnvironmentGrowth
    let home: URL
    let rules: IgnoreList
    @State private var query = ""

    private func signed(_ delta: Int64) -> String {
        (delta > 0 ? "+" : delta < 0 ? "−" : "") + bytes(abs(delta))
    }

    var body: some View {
        if let from = report.from, let change = report.folderChange, let rest = report.remainder {
            HStack {
                Text("\(from.formatted()) → \(report.to.formatted())").foregroundStyle(.secondary)
                Spacer()
                Text("Folder \(signed(change))").font(.headline)
            }
            if rest != 0 {
                Text("\(signed(rest)) outside individual comparisons, including other files or replaced items.")
                    .font(.callout).foregroundStyle(.secondary)
            }
        } else {
            Text("First available reading · \(report.to.formatted()) · \(bytes(report.folderBytes)) in this folder. Measure again to see growth.")
        }
        if report.partial {
            Label("Partial inventory. Some entries were skipped or exceeded the 1,024-item limit.", systemImage: "info.circle")
                .font(.callout).foregroundStyle(.orange)
        }
        TextField("Filter by name", text: $query)
        let visible = report.rows.filter { query.isEmpty || $0.name.localizedStandardContains(query) }
        if visible.isEmpty {
            ContentUnavailableView("No matching resources", systemImage: "externaldrive")
        } else {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 10) {
                    ForEach(visible) { row in
                        HStack {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(verbatim: row.name).font(.headline).lineLimit(1).truncationMode(.middle).help(row.name)
                                let before = row.previous.map(bytes) ?? "—"
                                let after = row.current.map(bytes) ?? "—"
                                if let from = report.from, report.to > from, let change = row.change, row.status == .matched {
                                    let rate = Double(change) * 60 / report.to.timeIntervalSince(from)
                                    if abs(rate) < Double(Int64.max) {
                                        Text("\(signed(Int64(rate)))/min · same identity · \(report.partial ? "partial survey" : "complete survey")")
                                    }
                                }
                                Text("\(row.status.rawValue) · \(before) → \(after)").foregroundStyle(.secondary)
                            }
                            Spacer()
                            if let delta = row.change {
                                Text(signed(delta)).monospacedDigit().foregroundStyle(delta > 0 ? Color.orange : .secondary)
                            }
                            if row.current != nil {
                                ResourceInspection(report: report, row: row, home: home, rules: rules)
                                    .id(report.to)
                            }
                        }
                        Divider()
                    }
                }.padding(14)
            }.panel()
        }
        Text("Inspection only. New here means absent from the earlier inventory. Sizes are included in the folder total and do not indicate reclaimable space.")
            .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }
}

private struct ResourceInspection: View {
    let report: EnvironmentGrowth
    let row: EnvironmentGrowth.Row
    let home: URL
    let rules: IgnoreList
    @State private var showing = false
    @State private var status: EnvironmentGrowth.Inspection?

    var body: some View {
        Button("Inspect") {
            status = report.inspect(row, home: home, ignoring: rules)
            showing = true
        }.accessibilityLabel("Inspect \(row.name)")
            .popover(isPresented: $showing) { [status] in
                VStack(alignment: .leading, spacing: 10) {
                    if let status {
                        Text(verbatim: shortPath(status.url)).font(.headline).textSelection(.enabled)
                        Text(status.detail).foregroundStyle(status.needsReview ? Color.orange : .secondary)
                        if status.needsReview { Text("Review with the owning harness. An exited process does not prove this run can be deleted.") }
                        Button("Show in Finder") {
                            guard let checked = report.inspect(row, home: home, ignoring: rules) else {
                                self.status = nil
                                return
                            }
                            NSWorkspace.shared.activateFileViewerSelecting([checked.url])
                        }
                    } else {
                        Text("This item changed, moved or became unavailable. Measure again.")
                    }
                }.padding(14).frame(width: 335).fixedSize(horizontal: false, vertical: true)
            }
    }
}
