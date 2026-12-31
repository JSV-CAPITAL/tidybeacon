import CoveCore
import SwiftUI

struct CleanupGoalStatus: View {
    let workspace: Workspace
    let reserve: StorageReserve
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
                        if disk.available < reserve.bytes {
                            Text("\(bytes(reserve.bytes - disk.available)) below your \(reserve.label) reserve. Review Trash receipts or local cloud downloads.")
                                .foregroundStyle(.orange)
                        } else {
                            Text("\(reserve.label) reserve met.").foregroundStyle(.secondary)
                        }
                    } else {
                        Text("Cleanup goal paused").font(.headline)
                        Text("The original volume reading can’t be compared.").foregroundStyle(.secondary)
                    }
                }
                Spacer()
                Button("Check Space") { maintenance.refreshGoal() }
                Button(maintenance.remainingGoal == 0 ? "Review Goal…" : "Continue Goal…") {
                    workspace.settingGoal = true
                }
            }
            .font(.callout).padding(12).panel(12).disabled(workspace.locked)
            .onAppear { maintenance.refreshGoal() }
        }
    }
}

struct ReceiptEstimate: View {
    let held: HeldInTrash?

    var body: some View {
        if let held {
            VStack(alignment: .leading) {
                Text("Verified in Trash · \(bytes(held.sinceStart)) since starting · \(bytes(held.earlier)) earlier")
                if held.skipped > 0 { Text("\(held.skipped) unverified receipts excluded.").foregroundStyle(.secondary) }
            }.monospacedDigit()
        } else {
            Text("Trash estimate unavailable")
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
    private enum Mode { case saved, recovery, custom }
    @State private var mode = Mode.custom
    @State private var targetChanged = false

    private var maintenance: Maintenance { workspace.maintenance }
    private var saved: CleanupGoal? { maintenance.cleanupGoal }
    private var existing: Bool { mode == .saved && saved != nil }
    private var recovery: CleanupGoal? {
        guard let disk = maintenance.goalDisk else { return nil }
        return metrics.health.reserve.recoveryGoal(at: disk.reading, volume: disk.volume,
            live: metrics.trends.forecast, background: workspace.planningDrop)
    }
    private var target: Int64? {
        switch mode {
        case .saved: saved?.amount
        case .recovery: recovery?.amount
        case .custom: SmartCleanup.target(amount, gigabytes: gigabytes)
        }
    }

    private var issue: String? {
        guard let disk = maintenance.goalDisk, disk.volume != nil,
              saved == nil || maintenance.remainingGoal != nil else {
            return "The original volume or capacity can’t be verified. Check again or remove the goal to start over."
        }
        guard let target else {
            return mode == .recovery ? "The warning is no longer current. Check space or choose a custom goal." : "Enter a positive whole number."
        }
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
                    targetChanged = false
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
                if let estimate = maintenance.goalDownloads {
                    Text("Eligible iCloud downloads · \(bytes(estimate.bytes)) at \(estimate.date.formatted()) · \(estimate.skipped) skipped. Check again to review.")
                        .font(.callout).foregroundStyle(.secondary)
                }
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
            mode = saved != nil ? .saved : recovery != nil ? .recovery : .custom
        }
    }

    @ViewBuilder private var editor: some View {
        if let disk = maintenance.goalDisk {
            let reserve = metrics.health.reserve
            Text("\(bytes(disk.available)) free · \(reserve.label) reserve · " +
                 (disk.available >= reserve.bytes ? "Reserve met" : "\(bytes(reserve.bytes - disk.available)) below reserve"))
                .font(.headline).monospacedDigit()
        }
        Picker("Free-space goal", selection: $mode) {
            if saved != nil { Text("Continue saved goal").tag(Mode.saved) }
            if recovery != nil || mode == .recovery {
                Text(recovery?.targetFree == metrics.health.reserve.bytes ? "Reach reserve" : "Restore headroom").tag(Mode.recovery)
            }
            Text("Custom").tag(Mode.custom)
        }.pickerStyle(.segmented)
        if mode == .custom {
            HStack {
                TextField("Extra space", text: $amount).frame(width: 90).monospacedDigit()
                Picker("Unit", selection: $gigabytes) {
                    Text("MB").tag(false)
                    Text("GB").tag(true)
                }.labelsHidden().frame(width: 76)
                Spacer()
                ForEach([5, 10, 30, 50], id: \.self) { value in
                    Button("\(value) GB") { gigabytes = true; amount = String(value) }
                }
            }
        } else if mode == .recovery, let plan = recovery {
            Text("Aim for \(bytes(plan.targetFree)) free · \(bytes(plan.amount)) to go. " +
                 (plan.targetFree == metrics.health.reserve.bytes ? "This targets the configured reserve." :
                  "This restores the measured level before the drop. Future writes may change the gap."))
        }
        if targetChanged { Text("The disk reading changed. Review the updated target and try again.").foregroundStyle(.orange) }
        if let issue { Text(issue).foregroundStyle(.orange) }
        Text(saved != nil && !existing ? "Continuing with this choice replaces the saved goal using current free space." :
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
            Text("Build a unified plan with a fresh Smart Scan. Scan Options controls folders, Mail, Advanced Cleanup and online checks.")
                .font(.callout).foregroundStyle(.secondary)
            Text("Quick Options checks caches, Xcode, installers and Trash receipts. Nothing is selected or moved.")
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

    private func save() -> Bool {
        let proposed = recovery
        let originalVolume = maintenance.goalDisk?.volume
        maintenance.refreshGoal()
        guard originalVolume == maintenance.goalDisk?.volume,
              mode != .recovery || proposed?.targetFree == recovery?.targetFree else {
            targetChanged = true
            return false
        }
        guard !workspace.locked, issue == nil, let target else { return false }
        if !existing {
            guard let goal = CleanupGoal(amount: target, start: maintenance.goalDisk?.reading,
                                         volume: maintenance.goalDisk?.volume) else { return false }
            maintenance.cleanupGoal = goal
            mode = .saved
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
                    ReceiptEstimate(held: result.inTrash)
                    Spacer()
                    if result.inTrash?.hasReceipts == true {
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
