import SwiftUI
import CoveCore

struct Overview: View {
    let workspace: Workspace
    let metrics: Metrics
    @State private var hovering: Page?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        GeometryReader { frame in
            let compact = frame.size.height < 625
            ScrollView {
                VStack(alignment: .leading, spacing: compact ? 14 : 20) {
                    banner.frame(height: min(276, max(206, frame.size.height * 0.36)))
                    CareDraftBanner(workspace: workspace)
                    Button { workspace.page = .malware } label: {
                        HStack {
                            Label("Protection", systemImage: workspace.protectionWarning ? "exclamationmark.shield" : "shield")
                            Text(workspace.maintenance.menuCoverage ?? "").foregroundStyle(.secondary)
                            Spacer()
                            Text("Review coverage").foregroundStyle(Color.ocean)
                        }.font(.callout).contentShape(Rectangle())
                    }.buttonStyle(.plain).disabled(workspace.locked)
                    if workspace.stoppedPreviewCount == 0 && workspace.maintenance.resumeDeepScan && workspace.care?.options.isQuick != true {
                        DeepScanPrompt(workspace: workspace, resuming: true)
                    }
                    CleanupGoalStatus(workspace: workspace, reserve: metrics.health.reserve)
                    HStack(alignment: .top, spacing: 16) {
                        VStack(alignment: .leading, spacing: 10) {
                            Text("Recommended next").font(.headline)
                            suggestions
                        }
                        VStack(alignment: .leading, spacing: 10) {
                            HStack {
                                Text("Free space").font(.headline)
                                Spacer()
                                if workspace.maintenance.cleanupGoal == nil {
                                    Button("Plan Cleanup…") { workspace.settingGoal = true }
                                        .buttonStyle(.link).disabled(workspace.locked)
                                }
                            }
                            Button {
                                workspace.monitorTab = .storage
                                workspace.page = .monitor
                            } label: {
                                StoragePreview(trends: metrics.trends, disk: metrics.disk)
                            }.buttonStyle(.plain).help("Open storage history")
                        }
                        .frame(width: min(396, frame.size.width * 0.365))
                    }.frame(height: compact ? 202 : 231)
                    VStack(alignment: .leading, spacing: 10) {
                        HStack {
                            Text("System monitor").font(.headline)
                            Button {
                                workspace.monitorTab = .health
                                workspace.page = .monitor
                            } label: { HealthBadge(assessment: metrics.assessment(for: workspace)) }
                                .buttonStyle(.plain).help("Open health monitoring and notification settings")
                            Spacer()
                            Button("View details") { workspace.monitorTab = .system; workspace.page = .monitor }
                                .buttonStyle(.link).tint(.ocean)
                        }
                        Snapshot(metrics: metrics).frame(height: compact ? 78 : 95).panel()
                    }
                }
                .frame(minHeight: frame.size.height, alignment: .center)
            }.scrollBounceBehavior(.basedOnSize)
        }
    }

    private var suggestions: some View {
        let items = recommendations
        return VStack(spacing: 0) {
            ForEach(items, id: \.page) { item in
                if item.page != items.first?.page { Divider().padding(.leading, 55) }
                Button {
                    if let signal = item.signal {
                        signal.review(workspace: workspace, metrics: metrics)
                        return
                    }
                    if item.page == .overview {
                        let hasTasks = workspace.selectedTaskCount > 0 || (workspace.care?.cleanup.count ?? 0) > 0
                        workspace.showingSuggestions = hasTasks
                        workspace.showingCoverage = !hasTasks && workspace.care?.isPartial == true
                    }
                    if let report = item.report { workspace.review(report) }
                    else { workspace.showResults(item.page) }
                } label: {
                    HStack(spacing: 10) {
                        Image(systemName: item.page.icon).font(.system(size: 16, weight: .medium))
                            .foregroundStyle(Color.ocean).frame(width: 30, height: 32)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(item.title).font(.system(size: 13, weight: .semibold))
                            Text(item.detail).font(.callout).foregroundStyle(.secondary)
                        }.lineLimit(1)
                        Spacer(minLength: 0)
                        if let amount = item.amount {
                            Text(bytes(amount)).monospacedDigit().fixedSize()
                        }
                        Image(systemName: "chevron.right").font(.caption.bold()).foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, 14).frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(Color.ocean.opacity(hovering == item.page ? 0.075 : 0))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain).help(item.detail)
                .onHover { hovering = $0 ? item.page : nil }
                .accessibilityElement(children: .combine)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 16)).panel()
        .animation(reduceMotion ? nil : .easeOut(duration: 0.14), value: hovering)
    }

    private struct Recommendation {
        let page: Page
        let title: String
        let detail: String
        var amount: Int64?
        var report: Report?
        var signal: MacHealth.Signal?
    }

    private var recommendations: [Recommendation] {
        var items = [Recommendation]()
        func add(_ page: Page, _ title: String, _ detail: String, amount: Int64? = nil, report: Report? = nil) {
            guard items.count < 3, !items.contains(where: { $0.page == page }) else { return }
            items.append(Recommendation(page: page, title: title, detail: detail, amount: amount, report: report))
        }

        if let interrupted = workspace.history?.interrupted {
            add(.activity, "Review interrupted cleanup", "\(interrupted.recorded) of \(interrupted.planned) results saved. Nothing resumes automatically.")
        }
        if let top = metrics.assessment(for: workspace).actions.first {
            items.append(Recommendation(page: top.id.destination, title: top.action, detail: top.evidence, signal: top.id))
        }
        if workspace.maintenance.pending != nil {
            add(.assistant, "Background scan ready", "Review the latest local checks. No files have been changed.")
        } else if workspace.maintenance.running {
            add(.assistant, "Background scan in progress", "View the schedule or stop the current scan.")
        } else if workspace.maintenance.reminderDue {
            add(.assistant, "Time for a Mac checkup", "Open Assistant for your maintenance reminder.")
        }
        let quick = workspace.care?.options.isQuick == true
        if workspace.selectedTaskCount > 0 {
            add(.overview, quick ? "Continue Quick Scan" : "Continue Smart Scan", "\(workspace.selectedTaskCount.formatted()) selected for review")
        }
        for page in Page.allCases where page != .overview {
            guard let files = workspace.picks[page], !files.isEmpty else { continue }
            add(page, "Continue \(page.rawValue)", "\(files.count.formatted()) selected for review · Still in place",
                amount: files.values.reduce(0, +))
        }
        if let scan = workspace.smart, let cleanup = workspace.care?.cleanup {
            if cleanup.count > 0 {
                add(.overview, quick ? "Review Quick Scan" : "Review Smart Scan tasks",
                    quick ? "Check caches and logs before choosing what to clean" : "Review cleanup, app updates and maintenance together",
                    amount: cleanup.bytes)
            } else if workspace.care?.isPartial == true {
                add(.overview, "Check skipped areas", "Smart Scan couldn’t check everything. See what was skipped.")
            }
            if scan.largeOrOld.count > 0, workspace.reports[.files] == nil, let report = scan.files {
                add(.files, "Review large or old files", "At least 100 MB or last changed 90 days ago or more",
                    amount: scan.largeOrOld.bytes, report: report)
            }
            if !scan.xcode.isEmpty {
                add(.developer, "Check Xcode build data", "Generated folders unchanged for at least seven days",
                    amount: CleanupOutcome.total(scan.xcode.map(\.bytes)))
            }
        }
        if let report = workspace.care, workspace.checks(for: report).contains(where: { $0.count > 0 && $0.category != .storage }) {
            add(.assistant, "Review your recommendations", quick ? "See findings from your local checks." : "See suggested next steps across all five categories.")
        }
        add(.space, "Explore storage", "See which files and folders grew.")
        add(.advanced, "Review developer storage", "Inspect caches, backups and old installers.")
        add(.duplicates, "Find exact duplicates", "Compare matching files and choose which copies to keep.")
        return items
    }

    private var banner: some View {
        ZStack(alignment: .leading) {
            LinearGradient(colors: [Color(red: 0.07, green: 0.17, blue: 0.24),
                                    Color(red: 0.075, green: 0.215, blue: 0.26)],
                           startPoint: .leading, endPoint: .trailing)
            GeometryReader { proxy in
                BeaconScene().frame(width: proxy.size.width * 0.57).frame(maxWidth: .infinity, alignment: .trailing)
            }
            VStack(alignment: .leading, spacing: 0) {
                Label("Mac storage", systemImage: "internaldrive").font(.headline).foregroundStyle(.white.opacity(0.85))
                if let disk = metrics.disk {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text(bytes(disk.available)).font(.system(size: 43, weight: .semibold)).monospacedDigit()
                        Text("free").font(.title2.weight(.medium))
                    }
                    .foregroundStyle(Color.lantern).lineLimit(1).minimumScaleFactor(0.75).padding(.top, 3)
                    Text("\(bytes(disk.total - disk.available)) used of \(bytes(disk.total))")
                        .font(.system(size: 13, weight: .medium)).foregroundStyle(.white.opacity(0.82)).padding(.top, 3)
                } else { Text("Storage unavailable").font(.title.bold()).padding(.top, 10) }
                Spacer(minLength: 15)
                HStack(spacing: 14) {
                    Button {
                        if let busy = workspace.busy { workspace.page = busy }
                        else if workspace.smart != nil { workspace.showingSummary = true }
                        else { workspace.startSmartScan() }
                    } label: {
                        Label(scanTitle, systemImage: "viewfinder")
                    }.buttonStyle(BeaconButton(onNavy: true))
                        .help("Review the last check or run a full scan with your Scan Options.")
                    if !workspace.scanning {
                        Button("Quick Scan") { workspace.startSmartScan(quick: true) }
                            .buttonStyle(.link).tint(.lantern).disabled(workspace.locked)
                            .help("Check caches, logs, startup items and running apps locally. Skip personal folders and online checks.")
                    }
                }
            }
            .foregroundStyle(.white).frame(maxWidth: 300, alignment: .leading)
            .padding(.vertical, 23).padding(.leading, 28)
        }
        .clipShape(RoundedRectangle(cornerRadius: 18))
        .overlay(RoundedRectangle(cornerRadius: 18).strokeBorder(Color.lantern.opacity(0.15)))
    }

    private var scanTitle: String {
        if workspace.scanning { return "View scan" }
        if workspace.care?.options.isQuick == true { return "Review Quick Scan" }
        return workspace.smart == nil ? "Run Smart Scan" : "Review Smart Scan"
    }
}

private struct StoragePreview: View {
    let trends: StorageTrends
    let disk: Disk?

    private var readings: [StorageTrend.Point] {
        let start = Date.now.addingTimeInterval(-7 * 86_400)
        var points = trends.history.points.filter { $0.date >= start }
        if let current = trends.current, current.date > (points.last?.date ?? .distantPast) {
            points.append(current)
        }
        return points
    }

    var body: some View {
        let points = readings
        return VStack(alignment: .leading, spacing: 9) {
            HStack {
                Text(trends.recording ? "Last 7 days" : "Current capacity").foregroundStyle(.secondary)
                Spacer()
                Image(systemName: "arrow.up.right").foregroundStyle(Color.ocean)
            }
            if trends.recording, let first = points.first, let last = points.last, last.date.timeIntervalSince(first.date) >= 3600 {
                let delta = last.free - first.free
                Text(delta == 0 ? "No change" : (delta < 0 ? "−" : "+") + bytes(abs(delta)))
                    .font(.system(size: 24, weight: .semibold)).foregroundStyle(Color.ocean).monospacedDigit()
                Trace(values: points.map { Double($0.free) }, dates: points.map(\.date), color: .ocean)
                Text("Since \(first.date.formatted(date: .abbreviated, time: .shortened))")
                    .font(.caption).foregroundStyle(.secondary)
            } else if let disk, disk.total > 0 {
                let fraction = Double(disk.available) / Double(disk.total)
                Text("\(fraction.formatted(.percent.precision(.fractionLength(1)))) free").font(.title2.weight(.semibold)).foregroundStyle(Color.ocean)
                ProgressView(value: fraction).tint(.ocean).accessibilityHidden(true)
                Spacer(minLength: 0)
                Text(trends.recording ? "Hourly readings will appear here." : "History paused. View storage settings")
                    .foregroundStyle(.secondary).font(.callout).fixedSize(horizontal: false, vertical: true)
            } else { Text("Storage unavailable") }
        }
        .padding(16).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .panel().contentShape(Rectangle()).accessibilityElement(children: .combine)
    }
}
