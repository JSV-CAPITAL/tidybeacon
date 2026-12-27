import SwiftUI
import CoveCore

struct Overview: View {
    let workspace: Workspace
    let metrics: Metrics
    @State private var hovering: Page?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        GeometryReader { frame in
            let compact = frame.size.height < 615
            VStack(alignment: .leading, spacing: 0) {
                banner.frame(height: min(280, frame.size.height * 0.365))
                Spacer(minLength: 14)
                Text("Recommended next").font(.title2.bold()).padding(.bottom, 9)
                let items = recommendations
                VStack(spacing: 0) {
                    ForEach(items, id: \.page) { item in
                        if item.page != items.first?.page { Divider().padding(.leading, 66) }
                        Button {
                            if item.page == .monitor {
                                workspace.monitorTab = metrics.trends.alert != nil || metrics.health.active[.storage] != nil
                                    ? .storage : .health
                            }
                            if item.page == .overview { workspace.showingSuggestions = workspace.care?.cleanup.count ?? 0 > 0 }
                            if let report = item.report { workspace.review(report) }
                            else { workspace.showResults(item.page) }
                        } label: {
                            HStack(spacing: 12) {
                                TileIcon(page: item.page)
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(item.title).font(.system(size: 14, weight: .semibold))
                                    Text(item.detail).foregroundStyle(.secondary)
                                }.lineLimit(1)
                                Spacer()
                                if let amount = item.amount {
                                    Text(bytes(amount)).font(.headline).monospacedDigit().fixedSize()
                                }
                                Image(systemName: "chevron.right").font(.callout.bold()).foregroundStyle(.secondary)
                            }
                            .padding(.horizontal, 14).frame(height: compact ? 58 : 66)
                            .background(item.page.color.opacity(hovering == item.page ? 0.075 : 0))
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .onHover { hovering = $0 ? item.page : nil }
                        .accessibilityElement(children: .combine)
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: 16)).panel()
                .animation(reduceMotion ? nil : .easeOut(duration: 0.14), value: hovering)
                Spacer(minLength: 14)
                HStack {
                    Text("System monitor").font(.title2.bold())
                    Button {
                        workspace.monitorTab = .health
                        workspace.page = .monitor
                    } label: { HealthBadge(health: metrics.health) }
                        .buttonStyle(.plain).help("Open health monitoring and notification settings")
                    Spacer()
                    Button { workspace.monitorTab = .system; workspace.page = .monitor } label: {
                        HStack(spacing: 4) {
                            Text("View details")
                            Image(systemName: "chevron.right").font(.caption.bold())
                        }.foregroundStyle(Color.ocean)
                    }.buttonStyle(.plain)
                }.padding(.bottom, 9)
                Snapshot(metrics: metrics).frame(height: compact ? 82 : 94).panel()
            }
        }
    }

    private struct Recommendation {
        let page: Page
        let title: String
        let detail: String
        var amount: Int64?
        var report: Report?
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
        if !workspace.detections.isEmpty {
            add(.malware, "Review flagged files", "Flagged by ClamAV · \(workspace.detections.count) to review · No automatic changes")
        }
        if let growth = metrics.trends.alert {
            add(.monitor, "Review storage growth", growth)
        }
        if workspace.maintenance.pending != nil {
            add(.assistant, "Background scan ready", "Review the latest local checks. No files have been changed.")
        } else if workspace.maintenance.running {
            add(.assistant, "Background scan in progress", "View the schedule or stop the current scan.")
        } else if workspace.maintenance.reminderDue {
            add(.assistant, "Time for a Mac checkup", "Open Assistant for your maintenance reminder.")
        }
        if metrics.health.alertCount > 0 {
            add(.monitor, metrics.health.summary, "Check current readings and review your alert settings.")
        }
        if workspace.selectedTaskCount > 0 {
            add(.overview, "Continue Smart Scan", "\(workspace.selectedTaskCount.formatted()) selected for review")
        }
        for page in Page.allCases where page != .overview {
            guard let files = workspace.picks[page], !files.isEmpty else { continue }
            add(page, "Continue \(page.rawValue)", "\(files.count.formatted()) selected for review · Still in place",
                amount: files.values.reduce(0, +))
        }
        if let scan = workspace.smart, let cleanup = workspace.care?.cleanup {
            if cleanup.count > 0 {
                add(.overview, "Review Smart Scan tasks", "Review cleanup, app updates and maintenance together",
                    amount: cleanup.bytes)
            } else if scan.isPartial {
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
        if let count = workspace.visibleUpdates?.rows.filter(\.available).count, count > 0 {
            add(.updates, "Review possible app updates", "\(count.formatted()) found in your last update check")
        }
        if let report = workspace.care, workspace.checks(for: report).contains(where: { $0.count > 0 && $0.category != .storage }) {
            add(.assistant, "Review your recommendations", "See suggested next steps across all five categories.")
        }
        add(.space, "See what’s taking up space", "Explore a drive or folder and track what grew.")
        add(.advanced, "Check developer caches and backups", "Inspect package caches, old installers and device storage.")
        add(.duplicates, "Find exact duplicates", "Compare matching files and choose which copies to keep.")
        return items
    }

    private var banner: some View {
        ZStack(alignment: .leading) {
            Color(red: 0.78, green: 0.92, blue: 1)
            if let image = Bundle.main.image(forResource: "Cove") {
                GeometryReader { size in
                    Image(nsImage: image).resizable().scaledToFill()
                        .frame(width: size.size.width, height: size.size.height, alignment: .trailing)
                        .accessibilityHidden(true)
                }
            }
            LinearGradient(colors: [Color(red: 0.88, green: 0.96, blue: 1).opacity(0.9), .clear],
                           startPoint: .leading, endPoint: .center)
            VStack(alignment: .leading, spacing: 0) {
                Label("Mac storage", systemImage: "internaldrive.fill")
                    .font(.system(size: 14, weight: .semibold))
                if let disk = metrics.disk {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text(bytes(disk.available)).font(.system(size: 40, weight: .bold, design: .rounded))
                        Text("free").font(.title2.weight(.medium))
                    }.padding(.top, 4)
                    GeometryReader { proxy in
                        Capsule().fill(.white.opacity(0.78))
                            .overlay(alignment: .leading) {
                                Capsule().fill(Color.ocean)
                                    .frame(width: proxy.size.width * (1 - Double(disk.available) / Double(disk.total)))
                            }
                    }.frame(width: 245, height: 8).padding(.vertical, 10)
                    Text("\(bytes(disk.total - disk.available)) used of \(bytes(disk.total))")
                        .font(.system(size: 13, weight: .medium))
                } else {
                    Text("Storage unavailable").font(.title.bold()).padding(.top, 10)
                }
                Spacer(minLength: 10)
                Button {
                    if let busy = workspace.busy { workspace.page = busy }
                    else if workspace.smart != nil { workspace.showingSummary = true }
                    else { workspace.startSmartScan() }
                } label: {
                    Label(workspace.scanning ? "View scan" : workspace.smart == nil ? "Run Smart Scan" : "Review Smart Scan",
                          systemImage: "sparkles")
                        .font(.system(size: 14, weight: .semibold)).foregroundStyle(.white)
                        .padding(.horizontal, 20).frame(height: 39).background(Color.ocean, in: Capsule())
                }.buttonStyle(.plain)
                    .help("Review files, app signatures, startup items, resource use and storage. Adjust optional checks in Scan Options.")
            }
            .foregroundStyle(Color.ink)
            .padding(.vertical, 17).padding(.leading, 26)
        }
        .clipShape(RoundedRectangle(cornerRadius: 20))
    }
}
