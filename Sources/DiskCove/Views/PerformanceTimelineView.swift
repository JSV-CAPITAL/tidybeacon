import CoveCore
import SwiftUI

struct PerformanceTimelineView: View {
    let health: HealthMonitor
    @Binding var tab: MonitorTab
    @Environment(\.dismiss) private var dismiss
    @State private var confirming = false
    @State private var turnOff = false

    private var timeline: PerformanceTimeline { health.timeline }
    private var entries: [PerformanceTimeline.Episode] {
        timeline.episodes.sorted {
            if ($0.status == .active) != ($1.status == .active) { return $0.status == .active }
            if $0.last.date != $1.last.date { return $0.last.date > $1.last.date }
            return $0.signal.rawValue < $1.signal.rawValue
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Performance Timeline").font(.title2.bold())
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
            }
            HStack {
                Toggle("Keep seven days of system readings", isOn: Binding(get: { timeline.enabled }, set: { enabled in
                    if enabled { health.resetTimeline(enabled: true) }
                    else { turnOff = true; confirming = true }
                })).toggleStyle(.switch).disabled(timeline.unreadable)
                Spacer()
                Button("Clear Timeline…") { turnOff = false; confirming = true }
                    .disabled(timeline.episodes.isEmpty && timeline.lastGap == nil && !timeline.unreadable)
            }
            Text("Saves up to 128 events on this Mac, without app names, paths or process IDs. Older events expire while TidyBeacon runs or when you reopen it. Turning this off clears only the timeline.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if let problem = health.timelineProblem {
                Label(problem, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
            }
            if let gap = timeline.lastGap {
                Label("Last sampling break · \(gap.formatted(date: .abbreviated, time: .standard)) · Activity may be missing.",
                      systemImage: "clock.badge.exclamationmark").font(.callout).foregroundStyle(.secondary)
            }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 14) {
                    if timeline.episodes.isEmpty {
                        Label(timeline.enabled ? "No events recorded yet." : "Turn on local recording to compare the start, peak and recovery of a slowdown.",
                              systemImage: "clock.arrow.circlepath").font(.headline)
                    }
                    ForEach(entries) { event in TimelineCard(event: event) }
                    VStack(alignment: .leading, spacing: 7) {
                        Text("How to read the timeline").font(.headline)
                        Text("CPU starts at 90% for one minute and recovers at 80% or lower. Memory warnings, serious thermal load and background groups flagged for review each start separate events. Overlapping events can share readings.")
                        Text("Peak marks the first highest reading of the event’s signal. For background activity it marks the highest observed worker count across groups. Other columns show when the signal was first observed and the last reading or first recovery.")
                        Text("Groups and writes can lag by 10 seconds, free space by 25 seconds. Partial totals exclude unavailable readings. Writes span volumes and can include overwrites. Free space can change independently.")
                        Text("Unknown means a reading was unavailable. Sleep, restarts and missed samples can interrupt an event. Readings suggest what to investigate and cannot establish the cause of a slowdown.")
                    }.font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }.padding(1)
            }
            Divider()
            HStack {
                Button("Review Running Apps") { dismiss(); tab = .apps }
                Button("Review Storage") { dismiss(); tab = .storage }
            }
        }
        .padding(22).frame(width: 700, height: 590)
        .alert(turnOff ? "Turn off and clear the timeline?" : "Clear the timeline?", isPresented: $confirming) {
            Button("Cancel", role: .cancel) {}
            Button(turnOff ? "Turn Off and Clear" : "Clear Timeline", role: .destructive) {
                health.resetTimeline(enabled: !turnOff && timeline.enabled)
            }
        } message: {
            Text("Only the timeline will be removed. Live alerts, app summaries and storage history stay in place.")
        }
    }
}

private struct TimelineCard: View {
    typealias Sample = PerformanceTimeline.Sample
    let event: PerformanceTimeline.Episode

    private var duration: String {
        Duration.seconds(event.last.date.timeIntervalSince(event.onset.date)).formatted(.time(pattern: .hourMinuteSecond))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(event.signal.rawValue).font(.headline)
                Spacer()
                Text(event.status.rawValue).foregroundStyle(event.status == .active ? Color.orange : .secondary)
                Text(duration).monospacedDigit().foregroundStyle(.secondary)
            }
            Grid(alignment: .trailing, horizontalSpacing: 14, verticalSpacing: 5) {
                GridRow {
                    Text("Reading").gridColumnAlignment(.leading)
                    Text("Onset")
                    Text("Peak")
                    Text(event.status == .recovered ? "Recovery" : "Last observed")
                }.fontWeight(.semibold)
                row("When") {
                    $0.date.formatted(.dateTime.month(.abbreviated).day()) + "\n" + $0.date.formatted(date: .omitted, time: .standard)
                }
                Divider()
                row("CPU load") { $0.cpu?.formatted(.percent.precision(.fractionLength(1))) ?? "Unknown" }
                row("Grouped workers") { point in
                    point.workers.map { "\($0)" + (point.workersPartial ? " partial" : "") } ?? "Unknown"
                }
                row("Memory pressure") { $0.pressure.rawValue }
                row("Swap used") { $0.swap.map(bytes) ?? "Unknown" }
                row("Thermal state") { $0.thermal.rawValue }
                row("Free space") { $0.free.map(bytes) ?? "Unknown" }
                row("Observed writes") { point in
                    point.writesPerSecond.map { bytes($0) + "/s" + (point.writesPartial ? " partial" : "") } ?? "Unknown"
                }
            }.monospacedDigit().font(.callout).multilineTextAlignment(.trailing)
            Divider()
            Text("Since onset · Swap \(change(event.onset.swap, event.last.swap)) · Free space \(change(event.onset.free, event.last.free))")
                .font(.callout).foregroundStyle(.secondary)
            if event.status == .interrupted {
                Text("Sampling stopped before recovery could be confirmed.").font(.callout).foregroundStyle(.secondary)
            }
        }.padding(16).panel()
    }

    private func row(_ label: String, _ reading: (Sample) -> String) -> some View {
        GridRow {
            Text(label).foregroundStyle(.secondary)
            Text(reading(event.onset)).frame(maxWidth: .infinity, alignment: .trailing)
            Text(reading(event.peak)).frame(maxWidth: .infinity, alignment: .trailing)
            Text(reading(event.last)).frame(maxWidth: .infinity, alignment: .trailing)
        }
    }

    private func change(_ start: Int64?, _ end: Int64?) -> String {
        guard let start, let end else { return "unknown" }
        if start == end { return "unchanged" }
        return (end > start ? "+" : "−") + bytes(abs(end - start))
    }
}
