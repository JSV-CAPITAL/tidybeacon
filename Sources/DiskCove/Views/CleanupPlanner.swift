import SwiftUI
import CoveCore

struct CleanupGoalEditor: View {
    let workspace: Workspace
    let metrics: Metrics
    @Environment(\.dismiss) private var dismiss
    @State private var amount = "10"
    @State private var gigabytes = true

    private var target: Int64? { SmartCleanup.target(amount, gigabytes: gigabytes) }
    private var shortfall: Int64? {
        guard let disk = metrics.disk else { return nil }
        let desired = Int64(metrics.health.limitGB) * 1_000_000_000
        guard desired < disk.total, desired > disk.available else { return nil }
        return (desired - disk.available + 999_999) / 1_000_000 * 1_000_000
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Label("Cleanup Planner", systemImage: "target").font(.title2.bold())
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
            if target == nil {
                Text("Enter a positive whole number.").foregroundStyle(.orange)
            } else if let target, let disk = metrics.disk, target > disk.total - disk.available {
                Text("That exceeds the space currently used on this volume.").foregroundStyle(.orange)
            }
            if let shortfall {
                Button("Use Health shortfall · \(bytes(shortfall))") { set(shortfall) }.buttonStyle(.link)
            }
            Text(workspace.care == nil
                 ? "Smart Scan will use your current scan options. Nothing moves until you review and confirm."
                 : "Use your latest Smart Scan and keep existing selections. Rescan to refresh the findings.")
            Text("The goal applies to this session. Files in Trash still occupy space.").foregroundStyle(.secondary)
            Divider()
            HStack {
                if workspace.maintenance.cleanupGoal != nil {
                    Button("Remove Goal") { apply(nil) }
                }
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button(workspace.care == nil ? "Scan & Plan" : "Review Plan") { apply(target) }
                    .keyboardShortcut(.defaultAction).disabled(target == nil || workspace.locked)
            }
        }.fixedSize(horizontal: false, vertical: true).padding(24).frame(width: 476)
        .onAppear { if let value = workspace.maintenance.cleanupGoal ?? shortfall { set(value) } }
    }

    private func set(_ value: Int64) {
        gigabytes = value.isMultiple(of: 1_000_000_000)
        amount = String(value / (gigabytes ? 1_000_000_000 : 1_000_000))
    }

    private func apply(_ goal: Int64?) {
        guard !workspace.locked else { return }
        workspace.maintenance.cleanupGoal = goal
        dismiss()
        if workspace.care != nil {
            workspace.showingSuggestions = true
            workspace.showResults(.overview)
        } else if goal != nil {
            workspace.startSmartScan(openPlanner: true)
        }
    }
}

struct PlannerPanel: View {
    let workspace: Workspace
    let care: CareReport
    let selected: [URL: Int64]
    private var goal: Int64? { workspace.maintenance.cleanupGoal }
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
                Button(goal == nil ? "Set Goal…" : "Edit Goal…") { workspace.settingGoal = true }.disabled(workspace.locked)
            }
            if let goal {
                HStack {
                    Text("\(bytes(picked)) selected · \(bytes(goal)) goal").fontWeight(.medium)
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
                if available > 0 && picked < (goal ?? Int64.max) {
                    Button(goal == nil || available + picked < (goal ?? 0) ? "Select Recommended" : "Select to Goal") {
                        workspace.picks[.overview] = care.cleanup.recommending(upTo: goal, keeping: selected)
                    }.disabled(workspace.locked)
                    .help("Add the largest eligible cache and log files first. Keep your current selections.")
                }
            }
        }.font(.callout).padding(15).panel(12)
    }

    private func guidance(_ picked: Int64, _ available: Int64) -> String {
        if let goal, picked >= goal {
            return "This is an estimate. Files in Trash still use space. Check the measured change in Activity."
        }
        if let goal, goal > care.cleanup.bytes {
            return "Even all results fall \(bytes(goal - care.cleanup.bytes)) short. Review storage in Space Explorer or choose a smaller goal."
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

struct CleanupProgress: View {
    let run: CareOutcome
    @State private var checked = false
    @State private var current: Int64?

    var body: some View {
        if let goal = run.goal {
            HStack {
                if let delta = checked ? current : run.freeSpaceChange {
                    let gained = max(0, delta)
                    Text("Goal · \(bytes(gained)) of \(bytes(goal)) gained since starting. Files in Trash still use space.")
                } else {
                    Text("Goal · \(bytes(goal)). Comparable free-space readings unavailable.")
                }
                Spacer()
                Button("Check Space Again") {
                    current = run.change(sinceRun: Disk()?.reading)
                    checked = true
                }.help("Compare current free space with the start of this run. Other disk activity affects the result.")
            }.font(.callout).monospacedDigit()
        }
    }
}
