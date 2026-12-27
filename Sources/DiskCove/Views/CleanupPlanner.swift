import SwiftUI
import CoveCore

struct PlannerPanel: View {
    let workspace: Workspace
    let care: CareReport
    let selected: [URL: Int64]
    private var goal: Int64? { workspace.maintenance.remainingGoal }
    private var sections: [SmartCleanup.Section] { care.cleanup.ranked }

    var body: some View {
        let picked = selected.values.reduce(0, +)
        let available = sections.filter(\.id.recommended).reduce(Int64(0)) { sum, section in
            sum + (selected.isEmpty ? section.bytes : section.items.reduce(Int64(0)) {
                $0 + (selected[$1.url] == nil ? $1.bytes : 0)
            })
        }
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label("Cleanup Planner", systemImage: "target").font(.headline)
                Spacer()
                ScanHistoryButton(maintenance: workspace.maintenance)
                Button(workspace.maintenance.cleanupGoal == nil ? "Set Goal…" : "Continue Goal…") { workspace.settingGoal = true }.disabled(workspace.locked)
            }
            if let goal, goal > 0 {
                HStack {
                    Text("\(bytes(picked)) selected · \(bytes(goal)) remaining").fontWeight(.medium)
                    Spacer()
                    Text(picked >= goal ? "Estimate covers goal" : "\(bytes(goal - picked)) to select")
                        .foregroundStyle(Color.ocean)
                }.monospacedDigit()
                ProgressView(value: Double(min(picked, goal)), total: Double(goal))
                    .accessibilityLabel("Selected toward cleanup goal")
            }
            HStack(spacing: 16) {
                Text(guidance(picked, available)).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity, alignment: .leading)
                if available > 0 && picked < (goal ?? Int64.max) && (workspace.maintenance.cleanupGoal == nil || goal != nil) {
                    Button(goal == nil || available + picked < (goal ?? 0) ? "Select Recommended" : "Select to Goal") {
                        workspace.maintenance.refreshGoal()
                        guard workspace.maintenance.cleanupGoal == nil || (goal ?? 0) > picked else { return }
                        workspace.picks[.overview] = care.cleanup.recommending(upTo: goal, keeping: selected)
                    }.disabled(workspace.locked)
                    .help("Add the largest eligible cache and log files first. Keep your current selections.")
                }
            }
        }.font(.callout).padding(15).panel(12)
            .onAppear { workspace.maintenance.refreshGoal() }
    }

    private func guidance(_ picked: Int64, _ available: Int64) -> String {
        if goal == 0 { return "Free-space goal reached. Review any remaining selections before acting." }
        if workspace.maintenance.cleanupGoal != nil && goal == nil { return "Goal paused. Check the original volume before continuing." }
        if let goal, picked >= goal {
            return "This is an estimate. Files in Trash still use space. Check the measured change in Activity."
        }
        if let goal, goal > care.cleanup.bytes {
            return "Even all results fall \(bytes(goal - care.cleanup.bytes)) short. Choose Continue Goal to check more locations."
        }
        if available > 0 {
            return "Start with \(bytes(available)) of old caches and logs. Selecting adds whole files, largest first."
        }
        if let next = sections.first(where: { section in
            !section.id.recommended && section.items.contains { selected[$0.url] == nil }
        }) {
            return "Review \(next.id.rawValue) next. Expand the group below and choose only what you no longer need."
        }
        return picked == 0 ? "No eligible cleanup items in this scan." : "All eligible items selected. Check the paths before continuing."
    }
}

struct ScanHistoryButton: View {
    let maintenance: Maintenance
    @State private var open = false
    @State private var clearing = false

    var body: some View {
        Button("Scan History") { open = true }
            .popover(isPresented: $open) {
                VStack(alignment: .leading, spacing: 12) {
                    HStack {
                        Text("Cleanup summaries").font(.headline)
                        Spacer()
                        Button("Done") { open = false }.keyboardShortcut(.defaultAction)
                    }
                    Text("Last eight Smart Scans on this Mac. Totals are estimates at scan time. File paths and selections aren’t saved here.")
                        .fixedSize(horizontal: false, vertical: true).foregroundStyle(.secondary)
                    if maintenance.summaries.isEmpty { Text("No saved summaries yet.") }
                    ForEach(maintenance.summaries) { item in
                        Divider()
                        HStack {
                            VStack(alignment: .leading) {
                                Text(item.date.formatted(date: .abbreviated, time: .shortened))
                                Text((item.background ? "Background" : "Manual") + (item.partial ? " · Partial" : ""))
                                    .foregroundStyle(.secondary).font(.callout)
                            }
                            Spacer()
                            Text("\(item.total.count.formatted()) items · \(bytes(item.total.bytes))").monospacedDigit()
                        }
                    }
                    if !maintenance.summaries.isEmpty {
                        Button("Clear Summaries…") { clearing = true }.buttonStyle(.link)
                            .confirmationDialog("Clear cleanup summaries?", isPresented: $clearing, titleVisibility: .visible) {
                                Button("Clear Summaries", role: .destructive) { maintenance.forgetSummaries() }
                            } message: { Text("Your current review, files and Activity stay in place.") }
                    }
                }.padding(18).frame(width: 382)
            }
    }
}
