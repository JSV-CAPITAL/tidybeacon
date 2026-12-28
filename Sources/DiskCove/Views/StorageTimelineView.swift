import CoveCore
import SwiftUI

struct StorageTimelineView: View {
    let metrics: Metrics
    @Environment(\.dismiss) private var dismiss
    @State private var confirming = false
    @State private var turnOff = false
    private var trends: StorageTrends { metrics.trends }
    private var timeline: StorageTimeline { trends.timeline }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Storage Timeline").font(.title2.bold())
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
            }
            HStack {
                Toggle("Record storage drops and recovery", isOn: Binding(get: { timeline.enabled }, set: { enabled in
                    if enabled { trends.resetTimeline(enabled: true) }
                    else { turnOff = true; confirming = true }
                })).toggleStyle(.switch).disabled(timeline.unreadable || (!trends.recording && !timeline.enabled))
                Spacer()
                Button("Clear Timeline…") { turnOff = false; confirming = true }
                    .disabled(timeline.events.isEmpty && !timeline.unreadable)
            }
            Text("Keeps up to 32 events for seven days on this Mac, including aggregate write activity. No paths, app names or identifiers are saved here. Turning this off clears only the timeline.")
                .foregroundStyle(.secondary)
            if timeline.enabled {
                Toggle("Measure tracked folders during fast drops", isOn: Binding(get: { trends.adaptive }, set: trends.setAdaptive))
                    .disabled(!trends.recording || trends.watching.isEmpty)
                Text(trends.watching.isEmpty ? "Choose folders in Storage first." :
                     "Checks free space every 10 seconds while open. A fast decline can trigger up to four extra folder checks per 15 minutes. These use your existing folder history. Nothing is removed.")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            if let problem = trends.timelineProblem {
                Label(problem, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
            }
            if !trends.recording { Text("Recording paused. Turn on Record history in Storage to resume.") }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 12) {
                    if timeline.events.isEmpty {
                        Label(timeline.enabled ? "No storage drops recorded yet." : "Turn on recording to compare changes in free space.",
                              systemImage: "clock.arrow.circlepath").font(.headline).padding(.vertical, 12)
                    }
                    ForEach(timeline.events) { event in StorageEventCard(event: event, metrics: metrics) }
                    Text("A rapid warning or a drop of at least \(trends.limitGB) GB within 24 hours starts an event. Recovery means free space reached its starting level. Gaps over 45 seconds, restarts and changed disks break the comparison.")
                    Text("Only comparable readings still in folder history can appear here. Brief drops can finish before a new measurement is ready.")
                }.padding(1)
            }
        }.font(.callout).padding(22).frame(width: 700, height: 590)
        .alert(turnOff ? "Turn off and clear Storage Timeline?" : "Clear Storage Timeline?", isPresented: $confirming) {
            Button("Clear Timeline", role: .destructive) { trends.resetTimeline(enabled: !turnOff && timeline.enabled) }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Folder measurements, rapid checks and other histories stay in place.")
        }
    }
}

private struct StorageEventCard: View {
    let event: StorageTimeline.Event
    let metrics: Metrics
    @Environment(Workspace.self) private var workspace
    @Environment(\.dismiss) private var dismiss
    private var trends: StorageTrends { metrics.trends }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label(event.rapid ? "Rapid drop" : "Storage drop", systemImage: "arrow.down.right.circle")
                Text(bytes(event.loss))
                Spacer()
                Text(event.status.rawValue).foregroundStyle(.secondary)
            }.font(.headline)
            HStack {
                reading("Free at start", event.start)
                reading("Lowest free", event.low)
                reading(event.status == .recovered ? "Recovered" : "Last observed", event.last)
            }
            if event.restored > 0 { Text("\(bytes(event.restored)) gained since the low point.") }
            Divider()
            folders
            Divider()
            context
            ViewThatFits(in: .horizontal) {
                HStack { actions }
                VStack(alignment: .leading) { actions }
            }.disabled(workspace.locked)
        }.fixedSize(horizontal: false, vertical: true).padding(16).panel()
    }

    private func reading(_ title: String, _ point: StorageTrend.Point) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title).foregroundStyle(.secondary)
            Text(bytes(point.free)).font(.headline).monospacedDigit()
            Text(point.date.formatted(date: .abbreviated, time: .standard)).font(.caption)
        }.frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder private var folders: some View {
        let blocked = trends.watching.filter { workspace.ignored.overlaps($0.location(in: trends.home)) }
        let report = StorageTimeline.Breakdown(event, history: trends.history, watching: trends.watching,
                                               excluding: trends.unavailable.union(blocked), home: trends.home, ignored: blocked)
        Text("Tracked folders · start to low point").fontWeight(.semibold)
        if let net = report.net, let unexplained = report.unexplained {
            HStack {
                Text("Net change  \(signed(net))")
                Spacer()
                Text("Estimated unexplained loss  \(bytes(unexplained))").fontWeight(.semibold)
            }.monospacedDigit()
            Text("Readings align within 20 seconds or less. Shared blocks and other changes can offset growth. A size change alone cannot establish cause or removable space.").foregroundStyle(.secondary)
        } else {
            Text("Unexplained amount unknown. \(report.rows.filter(\.aligned).count) of \(report.expected) tracked folders have aligned readings.").foregroundStyle(.secondary)
        }
        if report.expected == 0 {
            Text("No folders tracked. Choose folders in Storage to measure future changes. You can still investigate this drop.").foregroundStyle(.secondary)
        } else if !report.gaps.isEmpty {
            DisclosureGroup("Coverage gaps (\(report.gaps.count))") {
                ForEach(report.gaps) { gap in
                    LabeledContent(gap.id.name, value: gap.reason)
                }
            }
        }
        if report.rows.contains(where: \.aligned) {
            Text("Confirmed folder changes").font(.headline)
            ForEach(report.rows.filter(\.aligned)) { row in folderRow(row) }
        }
        if report.rows.contains(where: { !$0.aligned }) {
            Text("Possible contributors · different intervals").font(.headline)
            Text("These measurements fall outside the comparison window and are excluded from the estimate.").foregroundStyle(.secondary)
            ForEach(report.rows.filter { !$0.aligned }) { row in folderRow(row) }
        }
        if report.rows.contains(where: { $0.id.managed }) {
            Text("VM disks, runs and worktrees are inspection-only. Individual changes are included in their folder totals.")
                .foregroundStyle(.secondary)
        }
    }

    private func folderRow(_ row: StorageTimeline.Breakdown.Row) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(row.id.name).lineLimit(1).truncationMode(.middle)
                    Text("\(bytes(row.before)) → \(bytes(row.after))").monospacedDigit()
                }
                Spacer()
                Text(signed(row.change)).monospacedDigit()
                if row.id.managed && trends.includeResources {
                    EnvironmentGrowthButton(trends: trends, folder: row.id, from: row.from, to: row.to)
                } else {
                    Button(row.id.reviewTitle) {
                        dismiss()
                        row.id.review(in: workspace, home: trends.home)
                    }.disabled(workspace.locked)
                }
            }
            Text("\(row.from.formatted(date: .abbreviated, time: .standard)) → \(row.to.formatted(date: .abbreviated, time: .standard))")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    @ViewBuilder private var context: some View {
        Text("Possible contributors · activity only, excluded from estimates").fontWeight(.semibold)
        if let writes = event.observedWrites {
            Text("\(bytes(writes)) of observed writes in up to 10 minutes before the low point. Partial readings can include overwrites and other disks.")
        } else {
            Text("No positive write samples available for this interval.").foregroundStyle(.secondary)
        }
        let readings = trends.allocations.filter { $0.date >= event.start.date && $0.date <= event.low.date }
        if let first = readings.first, let last = readings.last, let changes = last.changes(from: first) {
            Text("APFS allocation \(signed(last.allocated - first.allocated)) · \(first.date.formatted()) → \(last.date.formatted())")
            ForEach(DiskDiagnostics.Allocation.Group.allCases, id: \.self) { group in
                if let amount = changes[group], amount != 0 {
                    LabeledContent(group.rawValue, value: signed(amount))
                }
            }
        } else {
            Text("No paired APFS readings in this interval. Optional volume comparisons last for this session only.")
                .foregroundStyle(.secondary)
        }
        Text("APFS can overlap folder usage. Current snapshots can retain blocks, but their count cannot explain a past drop.")
            .foregroundStyle(.secondary)
    }

    @ViewBuilder private var actions: some View {
        Button("Review Current Snapshots") { dismiss(); workspace.monitorTab = .diagnostics }
        Button("Running Apps") { dismiss(); workspace.monitorTab = .apps }
        Menu("Investigate Loss") {
            Button("Choose Folder…") {
                dismiss()
                workspace.chooseFolder(.space, investigating: event)
            }
            Button("Scan Startup Disk") {
                dismiss()
                workspace.explore(SpaceInventory.startup, investigating: event)
            }
        }.fixedSize().help("Read-only comparison with saved sizes and file dates during this drop.")
        Button("Plan Cleanup…") { dismiss(); workspace.settingGoal = true }
    }

    private func signed(_ value: Int64) -> String {
        (value > 0 ? "+" : value < 0 ? "−" : "") + bytes(abs(value))
    }
}
