import CoveCore
import SwiftUI

struct CleanupGoalStatus: View {
    let workspace: Workspace
    private var maintenance: Maintenance { workspace.maintenance }

    var body: some View {
        if let goal = maintenance.cleanupGoal {
            HStack(spacing: 12) {
                Image(systemName: "target").font(.title2).foregroundStyle(Color.ocean)
                VStack(alignment: .leading, spacing: 3) {
                    if let remaining = maintenance.remainingGoal, let disk = maintenance.goalDisk {
                        Text(remaining == 0 ? "Free-space goal reached" : "\(bytes(remaining)) left to reach your goal")
                            .font(.headline)
                        Text("Free space · \(bytes(goal.start.free)) at start → \(bytes(disk.available)) now · \(bytes(goal.targetFree)) target")
                            .foregroundStyle(.secondary).monospacedDigit()
                    } else {
                        Text("Cleanup goal paused").font(.headline)
                        Text("The original volume reading can’t be compared.").foregroundStyle(.secondary)
                    }
                }
                Spacer()
                Button(maintenance.remainingGoal == 0 ? "Review Goal…" : "Continue Goal…") {
                    workspace.settingGoal = true
                }
            }
            .font(.callout).padding(12).panel(12).disabled(workspace.locked)
            .onAppear { maintenance.refreshGoal() }
        }
    }
}

struct CleanupGoalEditor: View {
    let workspace: Workspace
    let metrics: Metrics
    @Environment(\.dismiss) private var dismiss
    @State private var amount = "10"
    @State private var gigabytes = true
    @State private var checking = false
    @State private var replaceSelection = false
    @State private var changed = false
    @State private var revision = 0

    private var maintenance: Maintenance { workspace.maintenance }
    private var saved: CleanupGoal? { maintenance.cleanupGoal }
    private var target: Int64? { SmartCleanup.target(amount, gigabytes: gigabytes) }
    private var existing: Bool { saved != nil && target == saved?.amount }
    private var shortfall: Int64? {
        guard let disk = maintenance.goalDisk else { return nil }
        return metrics.health.reserve.shortfall(free: disk.available, total: disk.total)
    }

    private var recentLoss: Int64? {
        guard let disk = maintenance.goalDisk else { return nil }
        return metrics.trends.rapid?.restoreAmount(at: disk.reading, volume: disk.volume)
    }

    private var issue: String? {
        guard let disk = maintenance.goalDisk, disk.volume != nil,
              saved == nil || maintenance.remainingGoal != nil else {
            return "The original volume or capacity can’t be verified. Check again or remove the goal to start over."
        }
        guard let target else { return "Enter a positive whole number." }
        if !existing && target > disk.total - disk.available { return "That exceeds the space currently used on this volume." }
        return nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Label("Cleanup Planner", systemImage: "target").font(.title2.bold())
                Spacer()
                Button("Check Again") {
                    maintenance.refreshGoal()
                    changed = false
                    revision += 1
                }
            }
            if let saved, let remaining = maintenance.remainingGoal, let disk = maintenance.goalDisk {
                Text(remaining == 0 ? "Goal reached · \(bytes(disk.available)) free" :
                        "\(bytes(remaining)) remaining · \(bytes(disk.available)) free")
                    .font(.headline).monospacedDigit()
                ProgressView(value: Double(max(0, saved.amount - remaining)), total: Double(saved.amount))
                    .accessibilityLabel("Measured free-space progress")
                Text("Started \(saved.start.date.formatted()) with \(bytes(saved.start.free)) free. Target \(bytes(saved.targetFree)). Free space reflects all disk activity.")
                    .font(.callout).foregroundStyle(.secondary)
            }
            if checking, let saved, let remaining = maintenance.remainingGoal, remaining > 0 {
                options(saved, remaining: remaining)
                Button("Back to Goal") { checking = false }.keyboardShortcut(.cancelAction)
            } else {
                editor
            }
        }.padding(22).frame(width: 574)
        .onAppear {
            maintenance.refreshGoal()
            if let value = saved?.amount ?? shortfall ?? recentLoss { set(value) }
        }
    }

    @ViewBuilder private var editor: some View {
        Text("How much extra space would you like?").font(.headline)
        HStack {
            TextField("Amount", text: $amount).frame(width: 90).monospacedDigit()
            Picker("Unit", selection: $gigabytes) {
                Text("MB").tag(false)
                Text("GB").tag(true)
            }.labelsHidden().frame(width: 76)
            Spacer()
            ForEach([5, 10, 30, 50], id: \.self) { value in
                Button("\(value) GB") { gigabytes = true; amount = String(value) }
            }
        }
        if let issue { Text(issue).foregroundStyle(.orange) }
        if let shortfall {
            Button("Reach \(metrics.health.reserve.label) reserve · add \(bytes(shortfall))") { set(shortfall) }.buttonStyle(.link)
        } else if let recentLoss {
            Button("Replace the recent drop · add \(bytes(recentLoss))") { set(recentLoss) }.buttonStyle(.link)
            Text("Based on measured loss, rounded up to whole MB. Future writes can change your free space.")
                .font(.callout).foregroundStyle(.secondary)
        }
        Text(saved != nil && !existing ? "Changing the amount starts a new goal from the current free space." :
                "The goal and starting volume reading stay on this Mac across launches. Selections aren’t saved. Files in Trash still occupy space.")
            .foregroundStyle(.secondary)
        if !existing || maintenance.remainingGoal != 0 {
            HStack {
                ScanOptions(workspace: workspace)
                Button("Quick Options") {
                    if save() { checking = true }
                }.disabled(issue != nil || workspace.locked)
                Button("Check Cloud Downloads") {
                    guard save() else { return }
                    dismiss()
                    workspace.scanGoalDownloads()
                }.disabled(issue != nil || workspace.locked)
            }
            Text("Build a unified plan with a fresh Smart Scan. Review caches, installers, Xcode data, duplicates and large or old files together. Scan Options controls folders, Advanced Cleanup, Mail and online checks.")
                .font(.callout).foregroundStyle(.secondary)
            Text("Quick Options checks common caches, Xcode, Downloads installers and Trash receipts separately. Nothing is selected or moved.")
                .font(.callout).foregroundStyle(.secondary)
            Text("Check Cloud Downloads scans file details in recognized drives on this volume. Review iCloud downloads here and other providers in Finder. macOS may request access.")
                .font(.callout).foregroundStyle(.secondary)
        }
        Divider()
        HStack {
            if saved != nil {
                Button(maintenance.remainingGoal == 0 ? "Finish Goal" : "Remove Goal") {
                    maintenance.cleanupGoal = nil
                    dismiss()
                }.disabled(workspace.locked)
            }
            Spacer()
            Button("Close") { dismiss() }.keyboardShortcut(.cancelAction)
            if !existing || maintenance.remainingGoal != 0 {
                if workspace.care != nil {
                    Button("Review Last Scan") {
                        guard save() else { return }
                        dismiss()
                        workspace.showingSuggestions = true
                        workspace.showResults(.overview)
                    }.disabled(issue != nil || workspace.locked)
                }
                Button("Build Unified Plan") {
                    if workspace.selectedTaskCount > 0 { replaceSelection = true }
                    else { buildPlan() }
                }.keyboardShortcut(.defaultAction).disabled(issue != nil || workspace.locked)
                    .confirmationDialog("Replace Smart Scan selections?", isPresented: $replaceSelection, titleVisibility: .visible) {
                        Button("Replace and Scan", role: .destructive) { buildPlan() }
                        Button("Cancel", role: .cancel) {}
                    } message: {
                        Text("A completed scan clears your current Smart Scan selections. Your files stay in place.")
                    }
            }
        }
    }

    private func buildPlan() {
        guard save() else { return }
        dismiss()
        workspace.startSmartScan(replacingSelection: true, openPlanner: true)
    }

    private func set(_ value: Int64) {
        gigabytes = value.isMultiple(of: 1_000_000_000)
        amount = String(value / (gigabytes ? 1_000_000_000 : 1_000_000))
    }

    private func save() -> Bool {
        maintenance.refreshGoal()
        guard !workspace.locked, issue == nil, let target else { return false }
        if !existing {
            guard let goal = CleanupGoal(amount: target, start: maintenance.goalDisk?.reading,
                                         volume: maintenance.goalDisk?.volume) else { return false }
            maintenance.cleanupGoal = goal
        }
        return maintenance.remainingGoal != 0
    }

    private func options(_ goal: CleanupGoal, remaining: Int64) -> some View {
        let home = maintenance.home
        let selected = Set(workspace.picks.values.flatMap { $0.keys } + workspace.explorerSelection.selected.map(\.url))
        return Inspection(title: "Checking cleanup options…", load: { [ignored = workspace.ignored, history = workspace.history] in
            try CleanupOptions(home: home, goal: goal, remaining: remaining, ignoring: ignored,
                               selected: selected, history: history, isRunning: appIsRunning, xcodeIsBusy: xcodeIsBusy)
        }) { result in
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text(result.inTrash.map { "\(bytes($0)) verified in Trash since starting" } ?? "Trash estimate unavailable")
                    Spacer()
                    if let held = result.inTrash, held > 0 {
                        Button("Review Receipts") {
                            dismiss()
                            workspace.page = .activity
                            workspace.showingRecovery = true
                        }
                    }
                }
                Text("Items in Trash still occupy space. Estimates below can overlap other reviews. Each tool checks again before cleanup.")
                    .foregroundStyle(.secondary)
                if changed { Text("The folder changed. Choose Check Again.").foregroundStyle(.orange) }
                if result.skipped > 0 { Text("\(result.skipped) busy, changed or unavailable.").foregroundStyle(.orange) }
                ScrollView {
                    VStack(alignment: .leading, spacing: 10) {
                        if result.options.isEmpty {
                            Text("No additional candidates verified. Selected and ignored locations are excluded.")
                        }
                        ForEach(result.options) { option in
                            Divider()
                            HStack {
                                Text(option.id == .downloads ? "Old installers" : option.id.name)
                                Spacer()
                                Text(bytes(option.bytes)).monospacedDigit()
                                Button(option.id.reviewTitle) {
                                    maintenance.refreshGoal()
                                    guard (maintenance.remainingGoal ?? 0) > 0 else {
                                        checking = false
                                        return
                                    }
                                    guard !workspace.locked, option.current(home: home, ignoring: workspace.ignored) else {
                                        changed = true
                                        return
                                    }
                                    dismiss()
                                    if option.id == .downloads { workspace.showingInstallers = true }
                                    option.id.review(in: workspace, home: home)
                                }
                            }
                        }
                        Button("Inspect in Space Explorer") { dismiss(); workspace.page = .space }.buttonStyle(.link)
                    }
                }
            }.font(.callout).disabled(workspace.locked)
        }.id(revision).frame(height: 260)
    }
}
