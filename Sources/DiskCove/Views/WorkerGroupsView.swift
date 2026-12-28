import CoveCore
import SwiftUI

extension WorkerGroup {
    var findings: String {
        var flags = [String]()
        if rapidGrowth { flags.append("Grew from \(minimumCount) to \(members.count) within a minute") }
        if sustainedCount { flags.append("16+ processes for a minute") }
        if sustainedCPU { flags.append("Sustained CPU") }
        if sustainedMemory { flags.append("Sustained memory") }
        if writes?.repeated == true { flags.append("Repeated writes") }
        return flags.joined(separator: " · ")
    }
}

struct WorkerGroupsView: View {
    let health: HealthMonitor
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Background groups").font(.title2.bold())
                Spacer()
                Button("Refresh") { health.refreshProcesses() }
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
            }
            if let report = health.processes {
                let groups = report.workers.filter { group in
                    query.isEmpty || group.name.localizedCaseInsensitiveContains(query) ||
                        group.parentName.localizedCaseInsensitiveContains(query) ||
                        String(group.parentPID).contains(query) || group.members.contains { String($0.pid).contains(query) }
                }
                let time = report.date.formatted(date: .omitted, time: .standard)
                let swap = health.scanContext.swapUsed?.formatted(.byteCount(style: .memory)) ?? "—"
                Text("Sampled \(time) · Pressure \(health.pressureText.lowercased()) · Mac swap \(swap)")
                    .font(.headline)
                TextField("Worker, parent or PID", text: $query).textFieldStyle(.roundedBorder)
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 10) {
                        WorkerGroupGuide(incomplete: report.workersIncomplete)
                        if groups.isEmpty {
                            ContentUnavailableView(query.isEmpty ? "No matching siblings observed" : "No matching groups",
                                                   systemImage: "square.stack.3d.up")
                        }
                        ForEach(groups) { group in WorkerGroupCard(group: group) }
                    }.padding(1)
                }
                Text("CPU of 100% equals one core. Review 80% CPU or 1 GiB for a minute, or three write intervals at 10 MiB/s spanning ten seconds within a minute. Writes can include overwrites across disks.")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            } else {
                ProgressView("Measuring processes…")
            }
        }.padding(22).frame(width: 640, height: 560)
    }
}

struct WorkerGroupGuide: View {
    let incomplete: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text("Background groups · Read only").font(.headline)
            Text("Processes with the same executable and direct parent. These are already in Background. App helpers are excluded. Shared memory can count more than once.")
            Text("Review groups that double to at least 8 workers within a minute or stay at 16 or more for a minute. Check for builds or tests in the parent before assuming a slowdown.")
            if incomplete {
                Label("Some processes or counters are unavailable. Observed totals may be partial.",
                      systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
            }
        }.font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }
}

struct WorkerGroupCard: View {
    let group: WorkerGroup

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack {
                Text("\(group.name) × \(group.members.count)").font(.headline).lineLimit(1).truncationMode(.middle)
                Spacer()
                Text("Parent \(group.parentName) · PID \(String(group.parentPID))")
                    .lineLimit(1).truncationMode(.middle).foregroundStyle(.secondary)
            }
            if group.needsReview { Text(group.findings).foregroundStyle(Color.ocean) }
            let reading = group.reading
            Text("Observed · \(metrics(reading.cpu, reading.residentBytes, reading.writesPerSecond))")
                .monospacedDigit()
            let duration = Int(reading.date.timeIntervalSince(group.since))
            Text(group.partial ? "\(duration) s sampled · Membership changed or counters unavailable" : "\(duration) s sampled")
                .font(.callout).foregroundStyle(.secondary)
            DisclosureGroup("Individual readings") {
                LazyVStack(alignment: .leading, spacing: 4) {
                    ForEach(group.members) { member in
                        Text("PID \(String(member.pid)) · \(metrics(member.cpu, member.residentBytes, member.writesPerSecond))")
                            .monospacedDigit().font(.callout)
                    }
                }.padding(.top, 5)
            }
        }.fixedSize(horizontal: false, vertical: true).padding(14).panel(12)
    }

    private func metrics(_ cpu: Double?, _ memory: Int64?, _ writes: Int64?) -> String {
        let usage = cpu?.formatted(.percent.precision(.fractionLength(1))) ?? "—"
        let size = memory?.formatted(.byteCount(style: .memory)) ?? "—"
        return "CPU \(usage) · Resident \(size) · Writes \(NetworkUsage.rate(writes))"
    }
}
