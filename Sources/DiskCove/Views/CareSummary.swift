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

    var tint: Color {
        switch self {
        case .cleanup: .ocean
        case .protection: .teal
        case .performance: .orange
        case .applications: .purple
        case .storage: .indigo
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

struct CareSummary: View {
    @Bindable var workspace: Workspace
    let report: CareReport
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        if workspace.showingSuggestions {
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
                        ForEach(workspace.checks(for: report).filter { $0.category == workspace.careCategory }) { check in
                            CheckRow(workspace: workspace, check: check)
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
                .font(.system(size: 32)).foregroundStyle(report.isPartial ? Color.orange : .teal)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 5) {
                Text(files == 0 ? "No cleanup items" : "\(bytes(report.cleanup.bytes)) to review")
                    .font(.title2.bold())
                Text("\(report.isPartial ? "Partial scan" : "Scan complete") · \(skipped) checks off · \(report.date.formatted(date: .abbreviated, time: .shortened))")
                    .font(.callout).foregroundStyle(.secondary)
            }
            Spacer()
            Button(selected > 0 ? "Continue (\(selected))" : "Review Tasks") {
                workspace.showingSuggestions = true
            }.buttonStyle(.borderedProminent).controlSize(.large)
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
                Image(systemName: category.symbol).font(.title2).foregroundStyle(category.tint)
                    .accessibilityHidden(true)
                Text(category.rawValue).font(.headline).lineLimit(1)
                HStack(spacing: 4) {
                    if partial { Image(systemName: "exclamationmark.triangle").foregroundStyle(.orange).accessibilityLabel("Partial") }
                    Text(count == 0 ? (partial ? "Incomplete" : "No findings") : "\(count) \(count == 1 ? "check" : "checks") to review")
                }.font(.caption).foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity).frame(height: 88)
            .background(category.tint.opacity(current ? 0.10 : 0), in: RoundedRectangle(cornerRadius: 12))
            .panel(12)
            .overlay(RoundedRectangle(cornerRadius: 12).stroke(current ? category.tint : .clear, lineWidth: 1.5))
            .contentShape(Rectangle())
        }.buttonStyle(.plain).accessibilityAddTraits(current ? .isSelected : [])
    }
}

struct CheckRow: View {
    let workspace: Workspace
    let check: CareCheck
    private var status: String {
        switch check.status {
        case .off: "Off"
        case .unavailable: "Unavailable"
        case .partial: "Partial"
        case .complete: "Checked"
        }
    }

    private var sample: String? {
        guard let report = workspace.care, check.count > 0 else { return nil }
        switch check.id {
        case .running:
            return report.heavyApps.prefix(3).map {
                let cpu = $0.cpu.map { " · \($0.formatted(.percent.precision(.fractionLength(0)))) CPU" } ?? ""
                return "\($0.name) · \(bytes($0.residentBytes))\(cpu)"
            }.joined(separator: "\n")
        case .startup: return report.startupFlags.prefix(3).map(\.label).joined(separator: ", ")
        case .updates:
            return report.updates?.excluding(workspace.maintenance.ignoredUpdates).rows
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
                    if check.status != .complete || check.count == 0 {
                        Text(status).font(.caption.weight(.medium))
                            .foregroundStyle(check.status == .partial || check.status == .unavailable ? Color.orange : .secondary)
                    }
                }
                Text(check.detail).font(.callout).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if let sample { Text(sample).font(.callout).lineLimit(3).truncationMode(.middle) }
            }
            Spacer(minLength: 4)
            if let size = check.bytes, size > 0 { Text(bytes(size)).monospacedDigit().fixedSize() }
            if check.status == .off {
                ScanOptions(workspace: workspace, title: "Options")
            } else {
                Button(check.count > 0 ? "Review" : "Open") { workspace.openCheck(check.id) }
                    .disabled(workspace.locked).accessibilityLabel("Open \(check.title)")
            }
        }.padding(15).panel(12)
    }
}
