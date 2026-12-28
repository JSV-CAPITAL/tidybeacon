import CoveCore
import SwiftUI

extension CareApp {
    var loadSummary: String {
        var parts = [String]()
        if sustainedCPU { parts.append("CPU for \(Int(cpuDuration ?? 0)) s") }
        if sustainedMemory { parts.append("Memory for \(Int(memoryDuration ?? 0)) s") }
        if writes?.repeated == true { parts.append("Repeated writes") }
        if parts.isEmpty { return historyDuration < 60 ? "Short history" : "Brief activity" }
        return parts.joined(separator: " · ")
    }
}

struct CarePerformanceReview: View {
    let result: CarePerformance
    let health: HealthMonitor?
    @Environment(\.dismiss) private var dismiss
    @State private var selected: ProcessLoad?
    @State private var unavailable: pid_t?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Running apps and background groups").font(.title2.bold())
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
            }
            let cpu = result.systemCPU?.formatted(.percent.precision(.fractionLength(0))) ?? "unavailable"
            Text("Sampled \(result.date.formatted()) · Mac CPU \(cpu) · Memory pressure \(result.pressure.rawValue.lowercased())")
                .font(.headline)
            if let swap = result.swapUsed {
                Text("Mac swap \(swap.formatted(.byteCount(style: .memory))) · Swap can remain high after pressure subsides.")
                    .font(.callout).foregroundStyle(.secondary)
            }
            Text("Includes matched helpers. CPU at or above 80% of one core and resident memory of at least 1 GiB need 60 seconds to count. A large footprint alone may be normal.")
                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if result.interrupted {
                Label("A sampling gap restarted the timeline. Retry in a minute.", systemImage: "clock")
            }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 10) {
                    if !result.workers.isEmpty || result.workersIncomplete {
                        WorkerGroupGuide(incomplete: result.workersIncomplete)
                        ForEach(result.workers.filter(\.needsReview)) { group in WorkerGroupCard(group: group) }
                    }
                    ForEach(result.observations) { app in
                        card(app)
                    }
                    ForEach(result.workers.filter { !$0.needsReview }) { group in WorkerGroupCard(group: group) }
                }.padding(1)
            }
            Text("Repeated writes require at least 3 intervals at 10 MiB/s or higher spanning 10 seconds in the last minute. Counters can be incomplete and include overwrites across all disks. They don’t measure space lost.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }.padding(22).frame(width: 640, height: 560)
        .sheet(item: $selected) { app in
            if let health { AppHistory(app: app, health: health) }
        }
    }

    private func card(_ app: CareApp) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    Text(app.name).font(.headline).lineLimit(1).truncationMode(.middle)
                    Text("\(app.loadSummary) · PID \(String(app.id))")
                        .font(.callout).foregroundStyle(app.needsReview ? Color.ocean : .secondary)
                }
                Spacer()
                Button("Live Details") {
                    guard let live = app.live(in: health?.processes), live.current != nil else {
                        unavailable = app.id
                        health?.refreshProcesses()
                        return
                    }
                    unavailable = nil
                    selected = live
                }.accessibilityLabel("Live details for \(app.name), PID \(String(app.id))")
            }
            if unavailable == app.id {
                Text("This instance ended, changed or has no recent reading. Refresh requested. Retry if the same app is still running.")
                    .font(.callout).foregroundStyle(.secondary)
            }
            if let duration = app.cpuDuration, let cpu = app.cpu {
                Text("CPU \(cpu.formatted(.percent.precision(.fractionLength(0)))) · High for \(durationText(duration))")
                if app.sustainedCPU {
                    Text("Check for a build or export. If unexpected, save work and review the busiest helpers before requesting a normal quit in Live Monitor.")
                        .foregroundStyle(.secondary)
                }
            }
            if let duration = app.memoryDuration {
                Text("Resident memory \(app.residentBytes.formatted(.byteCount(style: .memory))) · High for \(durationText(duration))")
                if app.sustainedMemory {
                    Text(result.pressure.elevated
                         ? "Memory pressure was elevated. Save work and close unused documents or tabs, then check pressure again."
                         : "Memory can be shared. Check current pressure and the trend before closing anything.")
                        .foregroundStyle(.secondary)
                }
            }
            if let writes = app.writes {
                Text("\(bytes(writes.bytes)) written in \(writes.intervals) high-rate intervals over \(durationText(writes.duration))")
                if writes.repeated {
                    Text("Check for backups, downloads or sync activity. Compare free space in Storage History before taking action.")
                        .foregroundStyle(.secondary)
                }
            }
            if !app.needsReview {
                Text("Observation only · \(durationText(app.historyDuration)) of history. Keep monitoring and retry in a minute if the Mac still feels slow.")
                    .foregroundStyle(.secondary)
            }
        }.fixedSize(horizontal: false, vertical: true).padding(14).panel(12)
    }

    private func durationText(_ duration: TimeInterval) -> String {
        duration < 1 ? "under 1 s" : "\(Int(duration)) s"
    }
}
