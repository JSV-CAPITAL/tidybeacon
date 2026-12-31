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

struct BackgroundDropView: View {
    let id: Date
    let metrics: Metrics
    @Environment(Workspace.self) private var workspace
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Storage Timeline · Background drop").font(.title2.bold())
                Spacer()
                Button("Refresh") { metrics.refresh() }
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
            }
            if metrics.health.inbox?.keepDiskHistory == true,
               let drop = workspace.maintenance.helperStatus?.diskHistory().first(where: { $0.id == id }) {
                Text("Only helper checks 10–30 minutes apart are compared. The low point is the lowest sampled value. Sleep, delays and missing readings can hide changes.")
                    .foregroundStyle(.secondary)
                ScrollView {
                    StorageEventCard(event: drop.event, metrics: metrics, background: drop).padding(1)
                }
            } else {
                ContentUnavailableView("This interval is no longer available", systemImage: "clock.arrow.circlepath")
            }
        }.font(.callout).padding(22).frame(width: 700, height: 590).onAppear { metrics.refresh() }
    }
}

private struct BackgroundResourceChanges: View {
    let drop: StorageTimeline.BackgroundDrop
    @Environment(Workspace.self) private var workspace
    @State private var identify = false
    @State private var unavailable = false

    var body: some View {
        let observed = drop.managedChanges
        let rows = observed.filter { !workspace.ignored.overlaps($0.folder.location(in: workspace.maintenance.home)) }
        VStack(alignment: .leading, spacing: 8) {
            Text("Confirmed individual changes · ranked by average rate").font(.headline)
            Text("Only matching identities from the start and low point are compared. These changes are inspection-only. They never add to folder totals or reduce unexplained loss.")
                .foregroundStyle(.secondary)
            if drop.managedPartial {
                Text("Partial coverage. Links are excluded. Some readings were missing or unmatched. Up to 32 changes per folder are shown from a pool of up to 1,024 readings.")
                    .foregroundStyle(.orange)
            }
            if rows.count != observed.count { Text("Some readings are hidden by your Ignore List.") }
            if observed.isEmpty {
                Text("No individual resource had two matching readings. A new or replaced item needs another baseline.")
            } else if !rows.isEmpty {
                Button(identify ? "Hide Current Names" : "Identify Current Names…") {
                    identify.toggle()
                    unavailable = false
                }.disabled(workspace.locked)
                if identify {
                    Inspection(title: "Checking current identities…", load: { [helper = workspace.maintenance.helper, id = drop.id, rules = workspace.ignored] in
                        try helper.resourceNames(for: id, ignoring: rules)
                    }) { names in
                        readings(rows, names: names)
                    }.id(workspace.ignored)
                } else {
                    readings(rows, names: nil)
                }
                if unavailable { Text("The item changed or access is unavailable. Nothing was opened.").foregroundStyle(.orange) }
            }
        }.padding(12).panel()
    }

    private func readings(_ rows: [StorageTimeline.BackgroundDrop.ManagedChange], names: [String: String]?) -> some View {
        ForEach(rows) { row in
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(row.folder.name).fontWeight(.semibold)
                    if let names {
                        Text(names[row.id] ?? "Name unavailable or item changed").lineLimit(1).truncationMode(.middle)
                    }
                    Text("\(row.rate < 0 ? "−" : "+")\(bytes(Int64(abs(row.rate))))/min · matched identity")
                    Text("\(bytes(row.before)) → \(bytes(row.low))").monospacedDigit()
                    Text("\(row.from.formatted()) → \(row.to.formatted())").foregroundStyle(.secondary)
                }
                Spacer()
                Text((row.change < 0 ? "−" : row.change > 0 ? "+" : "") + bytes(abs(row.change))).monospacedDigit()
                if let name = names?[row.id] {
                    Button("Reveal") {
                        let rules = IgnoreList(defaults: .standard)
                        guard rules == workspace.ignored,
                              let url = workspace.maintenance.helper.inspectResource(row, name: name, for: drop.id, ignoring: rules)
                        else { unavailable = true; return }
                        NSWorkspace.shared.activateFileViewerSelecting([url])
                    }.disabled(workspace.locked)
                }
            }
        }
    }
}

private struct StorageEventCard: View {
    let event: StorageTimeline.Event
    let metrics: Metrics
    var background: StorageTimeline.BackgroundDrop? = nil
    @Environment(Workspace.self) private var workspace
    @Environment(\.dismiss) private var dismiss
    private var trends: StorageTrends { metrics.trends }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label(event.rapid ? "Rapid drop" : "Storage drop", systemImage: "arrow.down.right.circle")
                Text(bytes(event.loss))
                Spacer()
                Text(background != nil && event.status == .active ? "Recovery unconfirmed" : event.status.rawValue)
                    .foregroundStyle(.secondary)
            }.font(.headline)
            if let estimate = background?.reserveMinutes {
                Text("At the warning, the reserve was about \(estimate.rounded(.up), format: .number) min away if the slower of two measured rates continued. Check current space before planning cleanup.")
            }
            HStack {
                reading("Free at start", event.start)
                reading("Lowest free", event.low)
                reading(event.status == .recovered ? "Recovered" : "Last observed", event.last)
            }
            if event.restored > 0 { Text("\(bytes(event.restored)) gained since the low point.") }
            Divider()
            if let background, !background.matches(metrics.disk?.reading, volume: metrics.disk?.volume) {
                Text("Couldn’t confirm this volume with a fresh reading. Folder comparisons, unexplained loss and a current cleanup target are unavailable.").foregroundStyle(.orange)
            } else {
                if background != nil, let disk = metrics.disk { guidance(disk) }
                folders
                Divider()
                context
                ViewThatFits(in: .horizontal) {
                    HStack { actions }
                    VStack(alignment: .leading) { actions }
                }.disabled(workspace.locked)
            }
        }.fixedSize(horizontal: false, vertical: true).padding(16).panel()
    }

    @ViewBuilder private func guidance(_ disk: Disk) -> some View {
        let reserve = metrics.health.reserve
        Text("Now · \(bytes(disk.available)) free · \(reserve.label) reserve").fontWeight(.semibold)
        if let plan = reserve.recoveryGoal(at: disk.reading, volume: disk.volume, background: background) {
            Text(plan.targetFree == reserve.bytes
                 ? "\(bytes(plan.amount)) below the reserve. Moving files to Trash alone leaves their space in use."
                 : "Reserve met. You can restore \(bytes(plan.amount)) of lost headroom to reach the free space measured before this drop.")
            Button("Plan Cleanup…") {
                guard let current = Disk(), reserve == metrics.health.reserve,
                      reserve.recoveryGoal(at: current.reading, volume: current.volume, background: background)?.targetFree == plan.targetFree
                else { metrics.refresh(); return }
                workspace.planningDrop = background
                dismiss()
                workspace.settingGoal = true
            }.disabled(workspace.locked)
        } else if disk.available >= reserve.bytes {
            Text("The current reserve is met. No cleanup is needed to reach it.")
        } else {
            Text("Choose a smaller reserve in Storage.").foregroundStyle(.orange)
        }
        Divider()
    }

    private func reading(_ title: String, _ point: StorageTrend.Point) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title).foregroundStyle(.secondary)
            Text(bytes(point.free)).font(.headline).monospacedDigit()
            Text(point.date.formatted(date: .abbreviated, time: .standard)).font(.caption)
        }.frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder private var folders: some View {
        let measured = background?.measuredFolders
        let watching = measured ?? trends.watching
        let blocked = watching.filter { workspace.ignored.overlaps($0.location(in: trends.home)) }
        let report = StorageTimeline.Breakdown(event, history: trends.history, watching: watching,
                                               excluding: measured == nil ? trends.unavailable : [],
                                               home: trends.home, ignored: blocked, background: background)
        Text(measured == nil ? "Tracked folders · start to low point" : "Helper folder totals · start to low point")
            .fontWeight(.semibold)
        if background != nil && measured == nil {
            Text("No helper folder totals for this interval. Showing any available live Storage readings. Choose folders in Alert Inbox to measure future drops after quit.").foregroundStyle(.secondary)
        } else if measured != nil && !report.gaps.isEmpty {
            Text("A new measurement can check coverage for the future. It cannot fill gaps in this drop.").foregroundStyle(.secondary)
        }
        if let net = report.net, let unexplained = report.unexplained {
            HStack {
                Text("Net change  \(signed(net))")
                Spacer()
                Text("Estimated unexplained loss  \(bytes(unexplained))").fontWeight(.semibold)
            }.monospacedDigit()
            Text("Readings align within 20 seconds or less. Shared blocks and other changes can offset growth. A size change alone cannot establish cause or removable space.").foregroundStyle(.secondary)
        } else if report.expected > 0 {
            Text("Unexplained amount unknown. \(report.rows.filter(\.aligned).count) of \(report.expected) tracked folders have aligned readings.").foregroundStyle(.secondary)
        }
        if report.expected == 0 {
            Text("Without tracked folders, the unexplained amount is unknown. Choose folders in Storage to measure future changes.").foregroundStyle(.secondary)
        } else if !report.gaps.isEmpty {
            DisclosureGroup("Coverage gaps (\(report.gaps.count))") {
                ForEach(report.gaps) { gap in
                    LabeledContent(gap.id.name, value: gap.reason)
                    if measured != nil {
                        if !blocked.contains(gap.id), let survey = workspace.maintenance.helperStatus?.recentSurvey(in: gap.id),
                           survey.started <= event.low.date, survey.ended >= event.start.date,
                           let change = survey.change, change > 0 {
                            Text("Possible contributor · \(bytes(change)) growth between surveys. Latest spans \(survey.started.formatted()) to \(survey.ended.formatted()). Excluded from the estimate.")
                        }
                        CoverageRetry(metrics: metrics, folder: gap.id).disabled(workspace.locked)
                    }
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
        if let background, background.hasManagedReadings {
            BackgroundResourceChanges(drop: background)
        } else if report.rows.contains(where: { $0.id.managed }) {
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
                if row.id.managed && trends.includeResources && background?.measuredFolders == nil {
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
        if let delta = event.swapChange(metrics.samples.map { ($0.date, $0.swapUsed) }) {
            LabeledContent("Swap change during loss", value: signed(delta))
            if delta > 0 {
                Text("Review memory use in Running Apps. Swap can overlap virtual memory allocation. Never add these amounts together.")
            }
        } else {
            Text("No continuous swap readings spanning this loss.").foregroundStyle(.secondary)
        }
        let incidents = metrics.health.timeline.episodes.filter {
            $0.signal == .pressure && $0.onset.date <= event.low.date && $0.last.date >= event.start.date
        }
        if let episode = incidents.first {
            Text("Memory pressure overlapped this drop · \(episode.onset.date.formatted()) – \(episode.last.date.formatted()).")
        } else {
            Text("No overlapping pressure episode recorded. Missing history cannot rule out pressure.").foregroundStyle(.secondary)
        }
        if let processes = metrics.health.processes {
            let writers = processes.recentWriters(since: max(event.start.date, event.low.date - 600), until: event.low.date)
            if !writers.isEmpty {
                Text("Top writers still running · sampled writes, not retained bytes").fontWeight(.medium)
                ForEach(writers.prefix(4), id: \.load.id) { writer in
                    LabeledContent(writer.load.name, value: bytes(writer.bytes))
                }
            }
        }
        if let writes = event.observedWrites {
            Text("\(bytes(writes)) of observed writes in up to 10 minutes before the low point. Partial readings can include overwrites and other disks.")
        } else {
            Text("No positive write samples available for this interval.").foregroundStyle(.secondary)
        }
        let readings = trends.allocations.filter { $0.date >= event.start.date && $0.date <= event.low.date }
        if let first = readings.first, let last = readings.last, let changes = last.changes(from: first) {
            Text("APFS allocation \(signed(last.allocated - first.allocated)) · \(first.date.formatted()) → \(last.date.formatted())")
            if let a = first.dataSnapshotCount, let b = last.dataSnapshotCount {
                LabeledContent("Data snapshots · count only", value: "\(a) → \(b)")
            } else {
                Text("Snapshot counts unavailable for one or both readings.").foregroundStyle(.secondary)
            }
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
        if background == nil { Button("Plan Cleanup…") { dismiss(); workspace.settingGoal = true } }
    }

    private func signed(_ value: Int64) -> String {
        (value > 0 ? "+" : value < 0 ? "−" : "") + bytes(abs(value))
    }
}
