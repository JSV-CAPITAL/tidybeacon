import SwiftUI
import CoveCore

extension CareCategory {
    var symbol: String {
        switch self {
        case .cleanup: "sparkles"
        case .protection: "checkmark.shield"
        case .performance: "gauge.with.dots.needle.67percent"
        case .applications: "square.stack.3d.up.fill"
        case .storage: "internaldrive"
        }
    }
}

extension CareTool {
    var page: Page {
        switch self {
        case .cleanup: .cleanup
        case .browser: .browser
        case .mail: .mail
        case .advanced: .advanced
        case .trash: .trash
        case .integrity: .integrity
        case .malware: .malware
        case .startup, .agents: .startup
        case .running: .monitor
        case .updates: .updates
        case .unused: .uninstaller
        case .leftovers: .leftovers
        case .files: .files
        case .duplicates: .duplicates
        case .similar: .similar
        case .developer: .developer
        }
    }
}

extension Workspace {
    func openCheck(_ tool: CareTool) {
        guard let care, !locked else { return }
        switch tool {
        case .cleanup: review(care.smart.cleanup)
        case .files:
            if let report = care.smart.files { review(report) } else { page = .files }
        case .similar:
            if let report = care.smart.similar { review(report) } else { page = .similar }
        case .duplicates:
            if let report = care.smart.duplicates { review(report) } else { page = .duplicates }
        default:
            if tool == .running { monitorTab = .apps }
            page = tool.page
            reviewTool = tool
        }
    }
}

struct DeepScanPrompt: View {
    let workspace: Workspace
    let resuming: Bool

    var body: some View {
        HStack(spacing: 14) {
            VStack(alignment: .leading, spacing: 4) {
                Label(resuming ? "Continue your checkup" : "Quick Scan · local checks", systemImage: "bolt")
                    .font(.headline)
                Text(resuming
                     ? "Only a reminder was saved. Deep Scan checks again with current Scan Options. No selections or approvals are restored."
                     : "Review your enabled local checks. Deep Scan checks again and includes your selected folders and optional checks.")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
            VStack(spacing: 7) {
                Button("Continue with Deep Scan") { workspace.startSmartScan() }
                if resuming {
                    Button("Dismiss Reminder") { workspace.maintenance.resumeDeepScan = false }.buttonStyle(.link)
                } else {
                    Button("Scan Coverage") { workspace.showingCoverage = true }.buttonStyle(.link)
                }
            }
        }.padding(14).panel(12).disabled(workspace.locked)
    }
}

struct CareSummary: View {
    @Bindable var workspace: Workspace
    let report: CareReport
    let metrics: Metrics
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        if workspace.showingCoverage {
            ScanCoverageView(workspace: workspace, report: report)
        } else if report.options.isQuick {
            VStack(alignment: .leading, spacing: 12) {
                DeepScanPrompt(workspace: workspace, resuming: false)
                SmartSummary(workspace: workspace, care: report)
            }
        } else if workspace.showingSuggestions {
            VStack(alignment: .leading, spacing: 12) {
                Button { workspace.showingSuggestions = false } label: {
                    Label("All five categories", systemImage: "chevron.left")
                }.buttonStyle(.link)
                SmartSummary(workspace: workspace, care: report)
            }
        } else {
            VStack(alignment: .leading, spacing: 16) {
                summary
                HStack(spacing: 8) {
                    ForEach(CareCategory.allCases) { category in categoryButton(category) }
                }
                ScrollView {
                    VStack(alignment: .leading, spacing: 10) {
                        CareHealth(workspace: workspace, metrics: metrics)
                        ForEach(workspace.checks(for: report).filter { $0.category == workspace.careCategory }) { check in
                            CheckRow(workspace: workspace, check: check)
                        }
                        if workspace.careCategory == .performance, let health = workspace.scanHealth {
                            PerformanceHistoryButton(health: health, smartCare: true).padding(15).panel(12)
                        }
                        if workspace.careCategory == .storage {
                            FolderCoverage(report: report.smart)
                            HStack {
                                Button("All Downloads") {
                                    if let downloads = report.smart.allDownloads { workspace.review(downloads) }
                                }.disabled(report.smart.downloads == nil)
                                Button("Advanced Cleanup") { workspace.page = .advanced }
                                Button("Storage History") { workspace.monitorTab = .storage; workspace.page = .monitor }
                            }
                        }
                    }.padding(1)
                }.id(workspace.careCategory)
                Text("Smart Cleanup counts each item once. Individual reports can overlap. Nothing has been moved.")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var summary: some View {
        let selected = workspace.selectedTaskCount
        let skipped = report.checks.filter { $0.status == .off }.count
        let files = report.cleanup.count
        return HStack(spacing: 15) {
            Image(systemName: report.isPartial ? "exclamationmark.circle.fill" : "checkmark.circle.fill")
                .font(.system(size: 32)).foregroundStyle(report.isPartial ? Color.orange : .ocean)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 5) {
                Text(files == 0 ? "No cleanup items" : "\(bytes(report.cleanup.bytes)) to review")
                    .font(.title2.bold())
                Text("\(report.isPartial ? "Partial scan" : "Scan complete") · \(skipped) checks off · \(report.date.formatted(date: .abbreviated, time: .shortened))")
                    .font(.callout).foregroundStyle(.secondary)
            }
            Spacer()
            Button("Scan Coverage") { workspace.showingCoverage = true }.tint(.ocean)
            Button(selected > 0 ? "Continue (\(selected))" : "Review Tasks") {
                workspace.showingSuggestions = true
            }.buttonStyle(BeaconButton())
        }.padding(18).panel()
    }

    private func categoryButton(_ category: CareCategory) -> some View {
        let current = workspace.careCategory == category
        let checks = workspace.checks(for: report).filter { $0.category == category }
        let count = checks.filter { $0.count > 0 }.count
        let partial = checks.contains { $0.status == .partial || $0.status == .unavailable }
        return Button {
            withAnimation(reduceMotion ? nil : .easeOut(duration: 0.16)) { workspace.careCategory = category }
        } label: {
            VStack(spacing: 6) {
                Image(systemName: category.symbol).font(.title2).foregroundStyle(current ? Color.ocean : .secondary)
                    .accessibilityHidden(true)
                Text(category.rawValue).font(.headline).lineLimit(1)
                HStack(spacing: 4) {
                    if partial { Image(systemName: "exclamationmark.triangle").foregroundStyle(.orange).accessibilityLabel("Partial") }
                    Text(checks.allSatisfy { $0.status == .off } ? "Off" : count == 0 ? (partial ? "Incomplete" : "No findings") : "\(count) \(count == 1 ? "check" : "checks") to review")
                }.font(.caption).foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity).frame(height: 80)
            .overlay(alignment: .topTrailing) {
                if current { Image(systemName: "checkmark").font(.caption.bold()).foregroundStyle(Color.ocean).padding(8).accessibilityHidden(true) }
            }
            .background(Color.ocean.opacity(current ? 0.10 : 0), in: RoundedRectangle(cornerRadius: 12))
            .panel(12)
            .overlay(RoundedRectangle(cornerRadius: 12).stroke(current ? Color.ocean : .clear, lineWidth: 1.5))
            .contentShape(Rectangle())
        }.buttonStyle(.plain).accessibilityAddTraits(current ? .isSelected : [])
    }
}

struct CheckRow: View {
    let workspace: Workspace
    let check: CareCheck
    var coverage: CareReport?
    @State private var showingPerformance = false
    private var status: String {
        switch check.status {
        case .off: "Off"
        case .unavailable: "Unavailable"
        case .partial: "Partial"
        case .complete: "Checked"
        }
    }

    private var applicationCoverage: AppInventoryCoverage? {
        guard let report = coverage ?? workspace.care else { return nil }
        switch check.id {
        case .unused: return report.usageInventory
        case .integrity: return report.integrity?.inventory
        case .updates: return report.updates.map(workspace.displayedVersions)?.inventory
        default: return nil
        }
    }

    private var sample: String? {
        guard let report = workspace.care, check.count > 0 else { return nil }
        switch check.id {
        case .running:
            let groups = report.performance.workers.filter(\.needsReview).map { "\($0.name) × \($0.members.count) · \($0.findings)" }
            let apps = report.heavyApps.map { "\($0.name) · \($0.loadSummary)" }
            return (groups + apps).prefix(3).joined(separator: "\n")
        case .startup: return report.startupFlags.prefix(3).map(\.label).joined(separator: ", ")
        case .updates:
            return report.updates.map(workspace.displayedVersions)?.rows
                .filter(\.available).prefix(3).map(\.app.name).joined(separator: ", ")
        case .unused: return report.unusedApps.prefix(3).map(\.name).joined(separator: ", ")
        default: return nil
        }
    }

    var body: some View {
        HStack(spacing: 14) {
            TileIcon(page: check.id.page)
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 8) {
                    Text(check.title).font(.headline)
                    if check.count > 0 {
                        Text(check.count.formatted()).font(.caption.bold()).monospacedDigit()
                            .padding(.horizontal, 6).padding(.vertical, 2)
                            .background(.secondary.opacity(0.12), in: Capsule())
                    }
                    if coverage != nil || check.status != .complete || check.count == 0 {
                        Text(status).font(.caption.weight(.medium))
                            .foregroundStyle(check.status == .partial || check.status == .unavailable ? Color.orange : .secondary)
                    }
                }
                Text(check.detail).font(.callout).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if let applicationCoverage { InventoryButton(coverage: applicationCoverage) }
                if check.id == .running, let result = (coverage ?? workspace.care)?.performance {
                    let cpu = result.systemCPU?.formatted(.percent.precision(.fractionLength(0))) ?? "unavailable"
                    Text("Mac CPU \(cpu) · Memory pressure \(result.pressure.rawValue.lowercased())")
                        .font(.callout).foregroundStyle(result.pressure.elevated ? Color.orange : Color.secondary)
                }
                if let coverage {
                    CheckGuidance(workspace: workspace, report: coverage, check: check)
                } else if let sample { Text(sample).font(.callout).lineLimit(3).truncationMode(.middle) }
            }
            Spacer(minLength: 4)
            if coverage == nil, let size = check.bytes, size > 0 { Text(bytes(size)).monospacedDigit().fixedSize() }
            if check.status == .off {
                ScanOptions(workspace: workspace, title: "Options")
            } else {
                VStack(alignment: .trailing, spacing: 8) {
                    if coverage != nil {
                        let title = check.id == .updates ? "Retry Online" : "Retry"
                        Button(title) { workspace.retryCheck(check.id) }
                            .disabled(check.id == .malware && workspace.maintenance.protection.refreshing)
                            .accessibilityLabel("\(title) · \(check.title)")
                    }
                    if check.id == .running, let report = coverage ?? workspace.care,
                       !report.performance.observations.isEmpty || !report.performance.workers.isEmpty {
                        Button(check.count > 0 ? "Review" : "Observations") { showingPerformance = true }
                            .accessibilityLabel("Review running apps and background groups")
                            .sheet(isPresented: $showingPerformance) {
                                CarePerformanceReview(result: report.performance, health: workspace.scanHealth)
                            }
                        Button("Live Monitor") { workspace.openCheck(.running) }.buttonStyle(.link)
                    } else {
                        Button(check.count > 0 ? "Review" : "Open") { workspace.openCheck(check.id) }
                            .accessibilityLabel("Open \(check.title)")
                    }
                }.disabled(workspace.locked)
            }
        }.padding(15).panel(12)
    }
}
