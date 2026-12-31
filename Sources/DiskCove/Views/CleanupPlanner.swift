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
            if let section = care.cleanup.sections.first(where: { $0.id == .advanced }),
               let item = section.items.first(where: { $0.cacheAdvice != nil && selected[$0.url] == nil }) {
                Text("Cache to review · \(item.title) · \(bytes(item.bytes)) · \(item.cacheAdvice ?? "")")
                    .fixedSize(horizontal: false, vertical: true)
            }
            CacheReceipts(rows: care.advanced?.observations ?? [])
            if let goal, goal > 0 {
                HStack {
                    Text("\(bytes(goal)) still needed").fontWeight(.medium)
                    Spacer()
                    Text("\(bytes(picked)) selected for Trash · still occupies space")
                }.monospacedDigit()
                if let saved = workspace.maintenance.cleanupGoal {
                    ProgressView(value: Double(max(0, saved.amount - goal)), total: Double(saved.amount))
                        .accessibilityLabel("Measured free-space progress")
                }
                Text("Unselected · \(bytes(available)) recommended · \(bytes(review.manual)) for manual review")
                if !review.rebuildOptions.isEmpty {
                    rebuildOptions(gap: goal - picked - available)
                }
                if review.shortfall > 0 {
                    Text(care.options.isQuick
                         ? "Quick Scan items fall \(bytes(review.shortfall)) short. Continue with Deep Scan for more options."
                         : "Even all Trash candidates fall \(bytes(review.shortfall)) short. Adjust Scan Options or check cloud downloads.")
                        .foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
                }
                HStack {
                    Button("Check Cloud Downloads") { workspace.scanGoalDownloads() }.disabled(workspace.locked)
                    if let estimate = workspace.maintenance.goalDownloads {
                        if estimate.guided > 0 {
                            Text("\(bytes(estimate.guided)) for manual Finder review. Excluded from estimated recovery.")
                        }
                        Text("\(bytes(estimate.bytes)) eligible iCloud downloads at \(estimate.date.formatted()) · \(estimate.skipped) skipped. Recheck to review.")
                    } else {
                        Text("Local iCloud downloads unchecked. Review separately while keeping originals.")
                            .foregroundStyle(.secondary)
                    }
                }.fixedSize(horizontal: false, vertical: true)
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

    private func rebuildOptions(gap: Int64) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Divider()
            Text(review.recommended > 0
                 ? "Recommended items leave a \(bytes(gap)) gap in the selection estimate"
                 : "Rebuildable folders to review for the remaining \(bytes(gap))")
                .fontWeight(.semibold)
            ForEach(review.rebuildOptions) { option in
                let item = option.item
                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(item.title).fontWeight(.medium)
                        Text(shortPath(item.url)).lineLimit(1).truncationMode(.middle).help(item.url.path)
                        Text(option.category == .browser
                             ? "Keep the browser closed. Sites may load more slowly next time."
                             : option.category == .advanced ? (item.cacheAdvice ?? "Quit the app first.")
                             : "Finish builds and quit Xcode. Your next build or indexing may take longer.")
                    }.foregroundStyle(.secondary)
                    Spacer()
                    VStack(alignment: .trailing, spacing: 4) {
                        Text(item.bytes >= gap ? "Meets selection estimate" : "\(bytes(gap - item.bytes)) below estimate")
                        Button("Add \(bytes(item.bytes)) to Plan") {
                            workspace.maintenance.refreshGoal()
                            guard let goal, goal > review.selected + review.recommended,
                                  workspace.care?.date == care.date,
                                  (workspace.picks[.overview] ?? [:]) == selected,
                                  !workspace.ignored.overlaps(item.url) else { return }
                            workspace.picks[.overview, default: [:]][item.url] = item.bytes
                        }.disabled(workspace.locked)
                        .accessibilityLabel("Add \(item.title), \(bytes(item.bytes)), to the plan")
                    }.monospacedDigit()
                }
            }
            Text("Estimates only. Review and confirm before moving anything to Trash.")
                .foregroundStyle(.secondary)
            Divider()
        }.fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder private var receipts: some View {
        if let saved = workspace.maintenance.cleanupGoal, let history = workspace.history {
            HStack {
                if receiptCheck > 0 || care.options.includeTrash {
                    Inspection(title: "Checking receipts…", load: { [inventory = workspace.trashInventory, ignored = workspace.ignored] in
                        try inventory.heldInTrash(since: saved.start.date, history: history, ignoring: ignored)
                    }) { result in
                        ReceiptEstimate(held: result)
                        if result?.hasReceipts == true {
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
                if receiptCheck == 0 && !care.options.includeTrash {
                    Text("Trash still occupies space.").foregroundStyle(.secondary)
                }
            }.id(saved.start.date)
        }
    }

    private func guidance(_ picked: Int64, _ available: Int64) -> String {
        if goal == 0 { return "Free-space goal reached. Review any remaining selections before acting." }
        if workspace.maintenance.cleanupGoal != nil && goal == nil { return "Goal paused. Check the original volume before continuing." }
        if let goal, picked >= goal {
            return "Enough files selected for review. Only measured free space advances the goal. Check Trash receipts or review cloud downloads."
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
