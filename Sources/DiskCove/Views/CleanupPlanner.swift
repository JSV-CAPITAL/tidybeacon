import SwiftUI
import CoveCore

struct PlannerPanel: View {
    let workspace: Workspace
    let care: CareReport
    let selected: [URL: Int64]
    private var goal: Int64? { workspace.maintenance.remainingGoal }
    let review: SmartCleanup.GoalReview
    @State private var receiptCheck = 0

    var body: some View {
        let picked = review.selected
        let available = review.recommended
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label("Unified Cleanup", systemImage: "target").font(.headline)
                Spacer()
                if goal != nil {
                    Button("Check Space") {
                        workspace.maintenance.refreshGoal()
                        if receiptCheck > 0 || care.options.includeTrash { receiptCheck += 1 }
                    }.disabled(workspace.locked)
                }
                ScanHistoryButton(maintenance: workspace.maintenance)
                Button(workspace.maintenance.cleanupGoal == nil ? "Set Goal…" : "Continue Goal…") { workspace.settingGoal = true }.disabled(workspace.locked)
            }
            if let goal, goal > 0 {
                HStack {
                    Text("\(bytes(goal)) still needed · \(bytes(picked)) selected").fontWeight(.medium)
                    Spacer()
                    Text(picked >= goal ? "Estimate covers goal" : "\(bytes(goal - picked)) estimate gap")
                        .foregroundStyle(Color.ocean)
                }.monospacedDigit()
                ProgressView(value: Double(min(picked, goal)), total: Double(goal))
                    .accessibilityLabel("Estimated selection toward remaining goal")
                Text("Unselected · \(bytes(available)) recommended · \(bytes(review.manual)) for manual review")
                if review.shortfall > 0 {
                    Text("Even all Trash candidates fall \(bytes(review.shortfall)) short. Adjust Scan Options or check cloud downloads.")
                        .foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
                }
                if picked < goal {
                    HStack {
                        Button("Check Cloud Downloads") { workspace.scanGoalDownloads() }.disabled(workspace.locked)
                        Text("Scan metadata separately. Review local downloads while keeping cloud originals.")
                            .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                }
                receipts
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

    @ViewBuilder private var receipts: some View {
        if let saved = workspace.maintenance.cleanupGoal, let history = workspace.history {
            HStack {
                if receiptCheck > 0 || care.options.includeTrash {
                    Inspection(title: "Checking receipts…", load: { [inventory = workspace.trashInventory, ignored = workspace.ignored] in
                        try inventory.verifiedBytes(since: saved.start.date, history: history, ignoring: ignored)
                    }) { result in
                        Text(result.map { "\(bytes($0)) verified in Trash since goal start" } ?? "Trash estimate unavailable")
                        if let held = result, held > 0 {
                            Button("Review Receipts") {
                                workspace.page = .activity
                                workspace.showingRecovery = true
                            }.buttonStyle(.link).disabled(workspace.locked)
                        }
                    }.id(receiptCheck)
                } else {
                    Button("Check Trash Receipts") { receiptCheck += 1 }
                        .buttonStyle(.link).disabled(workspace.locked)
                }
                Spacer()
                Text("Trash still occupies space.").foregroundStyle(.secondary)
            }.id(saved.start.date)
        }
    }

    private func guidance(_ picked: Int64, _ available: Int64) -> String {
        if goal == 0 { return "Free-space goal reached. Review any remaining selections before acting." }
        if workspace.maintenance.cleanupGoal != nil && goal == nil { return "Goal paused. Check the original volume before continuing." }
        if let goal, picked >= goal {
            return "This is an estimate. Files in Trash still use space. Check the measured change in Activity."
        }
        if available > 0 {
            return "Start with \(bytes(available)) of old caches and logs. Selecting adds whole files, largest first."
        }
        if let next = review.next {
            return "Review \(next.rawValue) next. Expand the group below and choose only what you no longer need."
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
