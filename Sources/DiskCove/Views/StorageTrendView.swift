import Charts
import CoveCore
import SwiftUI

extension TrackedFolder {
    var name: String {
        switch self {
        case .downloads: "Downloads"
        case .xcode: "Xcode DerivedData"
        case .docker: "Docker Desktop VM data"
        case .movies: "Movies"
        case .colima: "Colima VMs"
        case .lima: "Lima VMs"
        case .runs: "Codex test runs"
        case .worktrees: "Codex worktrees"
        case .ollama: "Ollama models"
        case .lmStudio: "LM Studio models"
        case .huggingFace: "Hugging Face models"
        case .codex: "Codex cache"
        case .cursor: "Cursor cache"
        case .claude: "Claude cache"
        case .gemini: "Gemini cache"
        case .chrome: "Chrome cache"
        case .slack: "Slack cache"
        case .vscode: "VS Code cache"
        case .custom(let path): path
        }
    }

    var reviewTitle: String {
        switch self {
        case .downloads: "Downloads"
        case .movies: "Large & Old"
        case .xcode: "Xcode"
        case .docker, .lima, .colima, .runs, .worktrees: "Environments"
        case .ollama, .lmStudio, .huggingFace: "Local Models"
        case .codex, .cursor, .claude, .gemini: "AI Assistants"
        case .chrome: "Browser Privacy"
        case .slack, .vscode: "Advanced Cleanup"
        case .custom: "Space Explorer"
        }
    }

    @MainActor func review(in workspace: Workspace, home: URL) {
        guard !workspace.locked else { return }
        switch self {
        case .downloads:
            if workspace.picks[.downloads]?.isEmpty == false { workspace.page = .downloads }
            else { workspace.start(.downloads) }
        case .movies:
            if workspace.picks[.files]?.isEmpty == false { workspace.page = .files }
            else { workspace.start(.files(location(in: home))) }
        case .xcode, .docker, .lima, .colima, .runs, .worktrees:
            workspace.showingEnvironments = self != .xcode
            workspace.showingDocker = false
            workspace.page = .developer
        case .ollama, .lmStudio, .huggingFace, .codex, .cursor, .claude, .gemini:
            workspace.showingAssistants = [.codex, .cursor, .claude, .gemini].contains(self)
            workspace.page = .ai
        case .chrome: workspace.page = .browser
        case .slack, .vscode: workspace.page = .advanced
        case .custom:
            if workspace.explorerSelection.count > 0 { workspace.page = .space }
            else if Self(folder: location(in: home), home: home, ignoring: workspace.ignored) == self {
                workspace.explore(location(in: home))
            } else { workspace.error = "This folder is unavailable or protected. Check access and investigate again." }
        }
    }
}

struct StorageTrendView: View {
    let metrics: Metrics
    @Environment(Workspace.self) private var workspace
    private var trends: StorageTrends { metrics.trends }
    private var days: Int { trends.historyDays }
    @State private var confirming = false
    @State private var clearingChecks = false
    @State private var showingTimeline = false

    private var end: Date { trends.current?.date ?? .now }
    private var start: Date { end.addingTimeInterval(-Double(days) * 86_400) }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                HStack {
                    Text("Storage history").font(.title2.bold())
                    Spacer()
                    Button("Disk Health") { workspace.monitorTab = .diagnostics }.disabled(workspace.locked)
                    Picker("History range", selection: Binding(get: { days }, set: { trends.historyDays = $0 })) {
                        ForEach([7, 30, 90], id: \.self) { days in Text("\(days) days").tag(days) }
                    }.pickerStyle(.segmented).labelsHidden().frame(width: 250)
                }
                HStack {
                    Label("Review screenshots and screen recordings in a local folder.", systemImage: "rectangle.dashed")
                        .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    Spacer()
                    Button("Screen Captures…") { workspace.chooseFolder(.files, captures: true) }.disabled(workspace.locked)
                }
                if let warning = trends.warning {
                    Label(warning, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                }
                if let warning = trends.forecast, warning.reserve == metrics.health.reserve {
                    rapidDrop(warning)
                }
                HStack {
                    Label("Storage Timeline", systemImage: "chart.line.downtrend.xyaxis").font(.headline)
                    Text(trends.timeline.enabled
                         ? (trends.recording ? "\(trends.timeline.events.count) events · 7 days" : "Paused")
                         : "Off").foregroundStyle(.secondary)
                    Spacer()
                    Button(trends.timeline.enabled ? "Review Timeline…" : "Set Up Timeline…") { showingTimeline = true }
                }.padding(14).panel()
                StorageInvestigationPanel(trends: trends, start: start, days: days)
                let checks = trends.history.recentRapidChecks()
                if !checks.isEmpty { rapidHistory(checks) }
                if let growth = trends.growth, let alert = trends.alert {
                    breakdown(growth, title: alert)
                }
                volumeComparison
                target
                graph
                HStack {
                    Picker("Flag growth of", selection: Binding(get: { trends.limitGB }, set: { trends.limitGB = $0 })) {
                        ForEach(StorageTrends.limits, id: \.self) { size in Text("\(size) GB").tag(size) }
                    }.fixedSize()
                    Text("within 24 hours").foregroundStyle(.secondary)
                    Spacer()
                    Toggle("Record history", isOn: Binding(get: { trends.recording }, set: { on in
                        trends.setRecording(on)
                        if on { metrics.refresh() }
                    })).toggleStyle(.switch)
                }
                Text("Also flags repeated growth when the net gain reaches this threshold over 3–7 days, with at least a tenth of the threshold on three separate days.")
                    .font(.callout).foregroundStyle(.secondary)
                folders
                HStack(spacing: 18) {
                    Text("Hourly free space, selected folder paths and size readings stay on this Mac. Readings expire after 90 days. Pausing keeps existing history.")
                        .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    Spacer()
                    Button("Clear History…") { confirming = true }
                }
            }.disabled(trends.clearing).padding(1)
        }
        .onChange(of: days) { trends.resetInvestigation() }
        .sheet(isPresented: $showingTimeline) { StorageTimelineView(metrics: metrics) }
        .onChange(of: workspace.ignored, initial: true) { trends.checkExclusions(workspace.ignored) }
        .confirmationDialog("Clear storage history and pause recording?", isPresented: $confirming, titleVisibility: .visible) {
            Button("Clear and Pause", role: .destructive) { trends.clear() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This removes the saved storage readings, Storage Timeline and folder choices. Your files and Activity stay in place.")
        }
    }

    private var volumeComparison: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Toggle("Compare APFS volumes", isOn: Binding(get: { trends.comparingVolumes },
                    set: trends.setComparingVolumes))
                    .font(.headline).toggleStyle(.switch).disabled(!trends.recording)
                Spacer()
                if trends.sampling != nil { ProgressView().controlSize(.small) }
                if trends.comparingVolumes {
                    Button("Measure Volumes") { trends.sampleVolumes() }
                        .disabled(trends.sampling != nil || workspace.locked)
                }
            }
            Text("When enabled, TidyBeacon measures the startup disk hourly or every 15 minutes during a drop. With adaptive tracking it can check every minute during a loss and include Data snapshot counts. Up to 48 totals stay in memory for 24 hours. Pausing, switching this off or quitting clears them.")
                .font(.callout).foregroundStyle(.secondary)
            if trends.allocationUnavailable {
                Text("Comparison requires a home folder on the startup Data volume and complete APFS readings.")
                    .foregroundStyle(.orange)
            } else if let last = trends.allocations.last {
                if let first = trends.allocations.dropLast().min(by: {
                    let start = trends.growth?.since ?? .distantPast
                    return abs($0.date.timeIntervalSince(start)) < abs($1.date.timeIntervalSince(start))
                }), let changes = last.changes(from: first) {
                    Divider()
                    HStack {
                        Text("Allocated · \(signed(last.allocated - first.allocated))").font(.headline)
                        Spacer()
                        Text("\(first.date.formatted(date: .abbreviated, time: .shortened)) → \(last.date.formatted(date: .abbreviated, time: .shortened))")
                            .foregroundStyle(.secondary).font(.callout)
                    }
                    ForEach(DiskDiagnostics.Allocation.Group.allCases, id: \.self) { group in
                        let amount = changes[group] ?? 0
                        if amount != 0 {
                            HStack {
                                Text(group.rawValue)
                                Spacer()
                                Text(signed(amount)).monospacedDigit()
                                if group == .vm {
                                    Button("Memory") { workspace.monitorTab = .system }
                                } else if group == .data {
                                    Button("Space Explorer") { workspace.page = .space }
                                } else {
                                    Button("Disk Health") { workspace.monitorTab = .diagnostics }
                                }
                            }.disabled(workspace.locked)
                        }
                    }
                    Text("This window can differ from the alert. Data includes tracked folders. Don’t add these changes to folder totals or treat them as removable space.")
                        .font(.callout).foregroundStyle(.secondary)
                } else {
                    Text("First reading · \(last.date.formatted()). Measure again to see changes.")
                        .foregroundStyle(.secondary)
                }
            }
        }.padding(16).panel()
    }

    private var target: some View {
        let goal = metrics.health.reserve.bytes
        return VStack(alignment: .leading, spacing: 9) {
            HStack {
                FreeSpaceTarget(metrics: metrics)
                Spacer()
                if let disk = metrics.disk {
                    if goal >= disk.total {
                        Text("Choose a smaller target").foregroundStyle(.orange)
                    } else if disk.available < goal {
                        Text("\(bytes(goal - disk.available)) below target").foregroundStyle(.orange)
                    } else if disk.available == goal {
                        Text("At target").foregroundStyle(.teal)
                    } else {
                        Text("\(bytes(disk.available - goal)) above target").foregroundStyle(.teal)
                    }
                }
            }.font(.headline)
            if trends.recording {
                Text("Rapid warnings use the last 1–3 minutes of readings while open. Repeated losses must put the reserve within an hour. Pausing history clears the estimate.")
                    .font(.callout).foregroundStyle(.secondary)
            }
            if let current = trends.current, let forecast = trends.history.forecast(at: current, target: goal) {
                let full = "Full in \(duration(forecast.daysToFull))"
                let target = "Target in \(duration(forecast.daysToTarget))"
                Text(forecast.daysToTarget > 0 ? "\(target) · \(full)" : full).fontWeight(.medium)
                Text("Rough estimates if the pace over the last \(forecast.days) days continues. Downloads and cleanup can change them quickly.")
                    .foregroundStyle(.secondary).font(.callout)
            } else if trends.recording {
                Text("Forecasts need at least three days of consistent free-space loss and regular readings.")
                    .foregroundStyle(.secondary).font(.callout)
            }
            HStack {
                Text("Shared with Health alerts").foregroundStyle(.secondary).font(.callout)
                Spacer()
                Button("Plan Cleanup…") { workspace.settingGoal = true }
                Button("Space Explorer") { workspace.page = .space }
                Button("Review Trash") { workspace.page = .trash }
            }.disabled(workspace.locked)
        }.padding(16).panel()
    }

    private func duration(_ days: Double) -> String {
        if days < 1 { return "under a day" }
        if days > 90 { return "over 90 days" }
        return days < 1.5 ? "about a day" : "about \(Int(days.rounded())) days"
    }

    private func rapidDrop(_ warning: StorageTrend.Pace.Warning) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            Label(trends.rapid == nil ? "Reserve outlook" : "Free space is falling quickly", systemImage: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange).font(.headline)
            Text(warning.estimate).fontWeight(.medium)
            Text("\(bytes(warning.drop)) lost since \(warning.since.formatted(date: .omitted, time: .standard)) · estimated \(bytes(warning.bytesPerMinute))/min")
                .monospacedDigit()
            Text("This short-term estimate can change as writes stop or files move. Check the folders below before deciding what to do.")
                .font(.callout).foregroundStyle(.secondary)
            Text("Based on sustained readings · next check in about \(Int(trends.diskInterval)) seconds. Not a prediction of reclaimable space.")
            if let point = trends.current, let disk = metrics.disk, warning.volume == disk.volume {
                Text("\(bytes(max(0, point.free - warning.reserve.bytes))) above reserve · \(bytes(point.free)) measured free")
                HStack {
                    Button("Measure Again") { metrics.refresh() }
                    Button("Investigate Growth") { trends.investigate(since: warning.since) }
                        .disabled(workspace.locked || trends.measuring || trends.investigating != nil)
                    Button("Plan Cleanup…") { workspace.settingGoal = true }.disabled(workspace.locked)
                }
            }
            recentWriters(since: warning.since, until: warning.date)
        }.fixedSize(horizontal: false, vertical: true).padding(16).panel()
    }

    private func rapidHistory(_ checks: [StorageTrend.RapidCheck]) -> some View {
        DisclosureGroup("Recent rapid checks · \(checks.count)") {
            VStack(alignment: .leading, spacing: 8) {
                Text("Up to eight checks over seven days. These summaries omit paths and process names. Folder comparisons can cover a longer interval than the drop and cannot prove its cause.")
                    .foregroundStyle(.secondary)
                ForEach(checks, id: \.date) { check in
                    Divider()
                    Text("\(check.since.formatted(date: .abbreviated, time: .standard)) → \(check.date.formatted(date: .omitted, time: .standard))")
                        .fontWeight(.medium)
                    Text("\(bytes(check.before)) → \(bytes(check.after)) free").monospacedDigit()
                    if let rise = check.largest {
                        Text("Largest measured increase · \(rise.area.rawValue) · +\(bytes(rise.bytes))")
                        Text("\(rise.from.formatted()) → \(rise.to.formatted())").foregroundStyle(.secondary)
                    } else if let count = check.compared {
                        Text(count == 0 ? "No comparable folder readings." : "No increase in the folders compared.")
                            .foregroundStyle(.secondary)
                    } else {
                        Text("Folder check pending or interrupted.").foregroundStyle(.secondary)
                    }
                }
                Button("Clear Rapid Checks…") { clearingChecks = true }
                    .disabled(trends.investigating != nil)
                    .confirmationDialog("Clear rapid check summaries?", isPresented: $clearingChecks, titleVisibility: .visible) {
                        Button("Clear Summaries", role: .destructive) { trends.clearRapidChecks() }
                        Button("Cancel", role: .cancel) {}
                    } message: {
                        Text("Folder measurements, storage history and monitoring preferences stay in place.")
                    }
            }.font(.callout).fixedSize(horizontal: false, vertical: true)
        }.padding(16).panel()
    }

    private func breakdown(_ growth: StorageTrend.Growth, title: String) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            Label(title, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange).font(.headline)
            if growth.drop > 0 {
                Text("From the high at \(growth.since.formatted(date: .abbreviated, time: .shortened))")
                    .foregroundStyle(.secondary).font(.callout)
            }
            if growth.lastHour > 0 {
                Label("\(bytes(growth.lastHour)) lost from the last hour’s high", systemImage: "clock")
                    .fontWeight(.medium)
            }
            ForEach(growth.recurring, id: \.folder) { pattern in
                HStack {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(pattern.folder?.name ?? "Home volume").lineLimit(1).truncationMode(.middle)
                        Text("Grew on \(pattern.growingDays) of \(pattern.days) measured days")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Text("+\(bytes(pattern.bytes)) net").monospacedDigit()
                    if let folder = pattern.folder { reviewButton(folder) }
                }
            }
            if growth.drop > 0 && growth.increases.isEmpty {
                Text("There’s no matching growth history yet. Investigate current sizes and choose folders below to compare future changes.")
            } else if !growth.increases.isEmpty {
                Text("Tracked folder increases · last 24 hours").font(.headline)
                ForEach(growth.increases, id: \.folder) { item in
                    Divider()
                    HStack {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(item.folder.name)
                            Text("\(item.from.formatted(date: .abbreviated, time: .shortened)) → \(item.to.formatted(date: .abbreviated, time: .shortened))")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Text("+\(bytes(item.bytes))").fontWeight(.medium).monospacedDigit()
                        if item.folder.managed && trends.includeResources {
                            EnvironmentGrowthButton(trends: trends, folder: item.folder, from: item.from, to: item.to)
                        } else { reviewButton(item.folder) }
                    }
                }
                if growth.reductions > 0 {
                    Text("Other tracked folders shrank by \(bytes(growth.reductions)).")
                }
                Text("These are measured increases around the alert. Other disk changes can offset growth. Only a fresh review can estimate what’s removable.")
                    .font(.callout).foregroundStyle(.secondary)
            }
            if growth.drop > 0 {
                Text("Folder checks and the drop can cover different intervals. Storage Timeline estimates unexplained loss only with aligned readings.")
                    .fixedSize(horizontal: false, vertical: true)
            }
            if growth.drop > 0 || growth.recurring.contains(where: { $0.folder == nil }) {
                HStack {
                    Button("Review Disk Health") { workspace.monitorTab = .diagnostics }
                    Button("Plan Cleanup…") { workspace.settingGoal = true }
                }.disabled(workspace.locked)
            }
            if growth.drop > 0, trends.rapid == nil { recentWriters(since: growth.since, until: end) }
        }.fixedSize(horizontal: false, vertical: true).padding(16).panel()
    }

    @ViewBuilder private func recentWriters(since: Date, until: Date) -> some View {
        if let report = metrics.health.processes {
            Divider()
            Text("Recent disk writers").font(.headline)
            let writers = report.recentWriters(since: since, until: until)
            if writers.isEmpty {
                Text("No positive write samples from live processes in this window.")
            }
            ForEach(writers.prefix(4), id: \.load.id) { writer in
                HStack {
                    Text(writer.load.name).lineLimit(1).truncationMode(.middle)
                    Spacer()
                    Text(bytes(writer.bytes)).monospacedDigit()
                    Button("Inspect") {
                        metrics.health.requestedWriter = writer.load
                        workspace.monitorTab = .apps
                    }.accessibilityLabel("Inspect writes by \(writer.load.name)")
                }
            }
            Text("Up to 10 minutes of available readings before the latest space check. Writes can overwrite files or go to other disks. These amounts don’t explain the drop on their own.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }

    private func reviewButton(_ folder: TrackedFolder) -> some View {
        Button(folder.reviewTitle) { folder.review(in: workspace, home: trends.home) }
            .help("Review \(folder.name) in \(folder.reviewTitle)")
            .accessibilityLabel("Review \(folder.name) in \(folder.reviewTitle)")
            .disabled(workspace.locked)
    }

    private var graph: some View {
        var points = trends.history.points.filter { $0.date >= start }
        if let current = trends.current, points.last?.date != current.date { points.append(current) }
        return VStack(alignment: .leading, spacing: 12) {
            if let first = points.first, let last = points.last {
                HStack(alignment: .firstTextBaseline) {
                    Text("\(bytes(last.free)) free").font(.title.bold()).monospacedDigit()
                    Spacer()
                    if points.count > 1 {
                        Text("\(signed(last.free - first.free)) since \(first.date.formatted(date: .abbreviated, time: .shortened))")
                            .foregroundStyle(.secondary)
                    }
                }
                Chart(points, id: \.date) { point in
                    let time = PlottableValue.value("Date", point.date)
                    let space = PlottableValue.value("GB free", Double(point.free) / 1e9)
                    LineMark(x: time, y: space).foregroundStyle(Color.ocean)
                    if point.date == last.date { PointMark(x: time, y: space).foregroundStyle(Color.ocean) }
                }
                .chartXScale(domain: start...end)
                .chartYScale(domain: .automatic(includesZero: false))
                .chartYAxis {
                    AxisMarks(position: .leading, values: .automatic(desiredCount: 4))
                }
                .chartXAxis {
                    AxisMarks(values: .automatic(desiredCount: 5)) { _ in
                        AxisGridLine()
                        AxisValueLabel(format: .dateTime.month(.abbreviated).day())
                    }
                }
                .frame(height: 130)
                Text("Free space in GB · \(points.count == 1 ? "First reading" : "Last reading") \(last.date.formatted(date: .abbreviated, time: .shortened))")
                    .font(.callout).foregroundStyle(.secondary)
            } else {
                ContentUnavailableView("No readings in this period", systemImage: "chart.xyaxis.line",
                    description: Text(trends.recording ? "Waiting for a valid disk reading." : "Resume recording to start a new history."))
                    .frame(height: 190)
            }
        }.padding(16).panel()
    }

    private var folders: some View {
        let changes = trends.history.changes(since: start, until: .now)
        let ranked = trends.watching.sorted {
            let left = changes[$0] ?? .min, right = changes[$1] ?? .min
            return left == right ? $0.name < $1.name : left > right
        }
        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("App and folder growth").font(.headline)
                Spacer()
                if trends.measuring { ProgressView().controlSize(.small) }
                Button("Measure Now") { trends.measureFolders() }
                    .disabled(trends.watching.isEmpty || trends.measuring || trends.investigating != nil)
                Button("Add Folder…") {
                    let panel = NSOpenPanel()
                    panel.canChooseFiles = false
                    panel.canChooseDirectories = true
                    panel.resolvesAliases = false
                    panel.message = "Choose a local home folder to track. Its relative path and allocated sizes will be saved on this Mac."
                    panel.prompt = "Track Folder"
                    if panel.runModal() == .OK, let folder = panel.url { trends.addFolder(folder) }
                }
                Menu("Choose Folders") {
                    ForEach(TrackedFolder.presets, id: \.self) { folder in
                        Toggle(folder.name, isOn: Binding(get: { trends.watching.contains(folder) },
                            set: { trends.setWatching(folder, enabled: $0) }))
                    }
                }.fixedSize()
            }.disabled(!trends.recording)
            EnvironmentTrackingControls(trends: trends)
            if let warning = trends.folderWarning {
                Label(warning, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
            }
            Text("Selected folders are measured locally every six hours while TidyBeacon runs. macOS may ask for access. Deselect a folder to forget its readings.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if let largest = ranked.first(where: { !trends.unavailable.contains($0) }),
               let change = changes[largest], change > 0 {
                Label("Largest measured increase · \(largest.name) +\(bytes(change))",
                      systemImage: "chart.line.uptrend.xyaxis").foregroundStyle(Color.ocean)
            }
            ForEach(ranked, id: \.self) { folder in
                Divider()
                folderRow(folder)
            }
            if !trends.watching.isEmpty {
                Text("Folder changes use allocated sizes and may not explain the entire disk change. Unavailable folders may be missing, unreadable or excluded by the Ignore List.")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }.padding(16).panel()
    }

    private func folderRow(_ folder: TrackedFolder) -> some View {
        let readings = trends.history.measurements.filter { $0.folder == folder && $0.date >= start }
        let url = folder.location(in: trends.home)
        return HStack(spacing: 12) {
            Label(folder.name, systemImage: "folder").lineLimit(1).truncationMode(.middle).help(shortPath(url))
            Spacer()
            if trends.unavailable.contains(folder) {
                Text("Unavailable").foregroundStyle(.secondary)
            } else if let first = readings.first, let last = readings.last {
                VStack(alignment: .trailing, spacing: 3) {
                    Text(bytes(last.bytes)).fontWeight(.medium)
                    Text(last.date.formatted(date: .abbreviated, time: .shortened)).font(.caption).foregroundStyle(.secondary)
                }
                VStack(alignment: .trailing, spacing: 3) {
                    if readings.count > 1 {
                        Text(signed(last.bytes - first.bytes)).foregroundStyle(last.bytes > first.bytes ? Color.orange : .secondary)
                        Text("Since \(first.date.formatted(date: .abbreviated, time: .shortened))").font(.caption).foregroundStyle(.secondary)
                    } else {
                        Text("First reading").font(.callout).foregroundStyle(.secondary)
                    }
                }
                if folder.managed && trends.includeResources {
                    EnvironmentGrowthButton(trends: trends, folder: folder)
                } else { reviewButton(folder) }
                RevealButton(url: url)
            } else {
                Text(trends.measuring ? "Measuring…" : "No readings in this period").foregroundStyle(.secondary)
            }
            if case .custom = folder {
                Button { trends.setWatching(folder, enabled: false) } label: {
                    Image(systemName: "minus.circle")
                }.buttonStyle(.borderless).accessibilityLabel("Stop tracking \(folder.name)")
                    .help("Stop tracking and forget this folder’s readings")
            }
        }.monospacedDigit().padding(.vertical, 3)
    }

    private func signed(_ size: Int64) -> String {
        (size > 0 ? "+" : size < 0 ? "−" : "") + bytes(abs(size))
    }
}
