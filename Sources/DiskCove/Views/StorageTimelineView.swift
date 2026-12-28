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
                    Text("Choose folders in Storage to compare growth. Enable automatic investigations separately to remeasure tracked folders during a drop. Only matching readings still in history can appear here.")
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
                                               excluding: trends.unavailable.union(blocked), home: trends.home)
        Text("Tracked folders · start to low point").fontWeight(.semibold)
        if let net = report.net, let unexplained = report.unexplained {
            HStack {
                Text("Net change  \(signed(net))")
                Spacer()
                Text("Estimated unexplained loss  \(bytes(unexplained))").fontWeight(.semibold)
            }.monospacedDigit()
            Text("Readings align within 20 seconds. Shared blocks and other changes can offset growth. These estimates don’t establish a cause or removable size.").foregroundStyle(.secondary)
        } else {
            Text("Unexplained amount unknown. \(report.rows.filter(\.aligned).count) of \(report.expected) tracked folders have aligned readings.").foregroundStyle(.secondary)
        }
        ForEach(report.rows) { row in
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(row.id.name).lineLimit(1).truncationMode(.middle)
                    if !row.aligned {
                        Text("Different interval · \(row.from.formatted()) → \(row.to.formatted())")
                            .font(.caption).foregroundStyle(.secondary)
                    }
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
        }
        if report.rows.contains(where: { $0.id.managed }) {
            Text("VM disks, runs and worktrees are inspection-only. Individual changes are included in their folder totals.")
                .foregroundStyle(.secondary)
        }
    }

    @ViewBuilder private var context: some View {
        Text("Related activity · excluded from estimates").fontWeight(.semibold)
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
        Button("Space Explorer") { dismiss(); workspace.page = .space }
        Button("Plan Cleanup…") { dismiss(); workspace.settingGoal = true }
    }

    private func signed(_ value: Int64) -> String {
        (value > 0 ? "+" : value < 0 ? "−" : "") + bytes(abs(value))
    }
}
