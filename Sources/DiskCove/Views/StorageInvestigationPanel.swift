import CoveCore
import SwiftUI

struct StorageInvestigationPanel: View {
    let trends: StorageTrends
    let start: Date
    let days: Int
    @Environment(Workspace.self) private var workspace
    @State private var expanded = false
    @State private var prioritize = true

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label("Storage recovery", systemImage: "chart.bar.xaxis").font(.headline)
                Spacer()
                if trends.investigating != nil {
                    ProgressView().controlSize(.small)
                    Button("Cancel") { trends.resetInvestigation() }
                } else {
                    Button("Investigate Now") {
                        expanded = false
                        trends.investigate(since: start)
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(workspace.locked)
                }
            }
            Toggle("Investigate spikes in tracked folders", isOn: Binding(get: { trends.automaticChecks },
                set: trends.setAutomaticChecks))
                .toggleStyle(.checkbox).disabled(!trends.recording || trends.watching.isEmpty)
            Text(trends.recording && !trends.watching.isEmpty
                 ? "Rapid warnings and growth above your threshold can recheck previously measured tracked folders, at least 15 minutes apart while running. Up to eight rapid checks stay on this Mac for seven days. No automatic cleanup."
                 : "Record history and choose folders below to enable automatic investigations.")
                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if let phase = trends.investigating {
                Text(phase).lineLimit(1).truncationMode(.middle)
            } else if let report = trends.investigation {
                if let before = workspace.cleanupSession?.before, before.date >= report.date {
                    Text("Cleanup since this check. Investigate again to refresh estimates.").foregroundStyle(.secondary)
                } else {
                    results(report)
                }
            } else {
                Text("Rank Downloads, Movies, developer storage, models, app caches and tracked folders. macOS may ask for access. Nothing is removed or added to tracking.")
                    .foregroundStyle(.secondary)
            }
            if let session = workspace.cleanupSession {
                Divider()
                HStack {
                    if let change = session.change, let before = session.before, let after = session.after {
                        let delta = (change > 0 ? "+" : change < 0 ? "−" : "") + bytes(abs(change))
                        Text("Last cleanup · \(bytes(before.free)) → \(bytes(after.free)) free (\(delta))").monospacedDigit()
                    } else {
                        Text("Last cleanup · Space change unavailable")
                    }
                    Spacer()
                    Button("View Activity") { workspace.page = .activity }.disabled(workspace.locked)
                }
                Text("Free space reflects all disk activity. Moving files to Trash usually leaves the space in use.")
                    .foregroundStyle(.secondary)
            }
        }
        .font(.callout).fixedSize(horizontal: false, vertical: true).padding(16).panel()
    }

    @ViewBuilder private func results(_ report: StorageInvestigation) -> some View {
        let items = (prioritize ? report.reviewOrder : report.items).filter { $0.reading.bytes > 0 || ($0.previous?.bytes ?? 0) > 0 }
        if items.isEmpty {
            Text("No measurable data in the checked folders. Use Space Explorer to check a different location.")
        } else {
            HStack {
                Picker("Order", selection: $prioritize) {
                    Text("Review first").tag(true)
                    Text("Largest first").tag(false)
                }.pickerStyle(.segmented).labelsHidden().fixedSize()
                Spacer()
                Button("Plan Cleanup…") { workspace.settingGoal = true }.disabled(workspace.locked)
            }
            let scope = report.automatic ? "Automatic · Tracked folders · 24 hours" : "Manual · \(days) days"
            Text("\(scope) · \(report.date.formatted(date: .abbreviated, time: .shortened))")
                .foregroundStyle(.secondary)
            ForEach(items.prefix(expanded ? items.count : 4)) { item in
                Divider()
                row(item)
            }
            if items.count > 4 {
                Button(expanded ? "Show fewer" : "Show all \(items.count) folders") { expanded.toggle() }
                    .buttonStyle(.link)
            }
            Text("Review first prioritizes candidates in growing folders. Estimates can overlap and include older data. Each tool checks again before cleanup.")
                .foregroundStyle(.secondary)
        }
        if !report.unavailable.isEmpty {
            DisclosureGroup("\(report.unavailable.count) unavailable or changed") {
                Text(report.unavailable.map(\.name).joined(separator: ", "))
                    .frame(maxWidth: .infinity, alignment: .leading).foregroundStyle(.secondary)
            }
        }
        Button("Dismiss results") { trends.resetInvestigation() }.buttonStyle(.link)
    }

    private func row(_ item: StorageInvestigation.Item) -> some View {
        let folder = item.id
        let url = folder.location(in: trends.home)
        return HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text(folder.name).font(.body.weight(.medium)).lineLimit(1).truncationMode(.middle).help(url.path)
                if let previous = item.previous {
                    let delta = item.reading.bytes - previous.bytes
                    let amount = (delta > 0 ? "+" : delta < 0 ? "−" : "") + bytes(abs(delta))
                    Text("\(amount) since \(previous.date.formatted(date: .abbreviated, time: .shortened))")
                        .foregroundStyle(delta > 0 ? Color.orange : Color.secondary)
                } else {
                    Text("No comparable reading").foregroundStyle(.secondary)
                }
                if let review = item.reviewBytes, review > 0 {
                    let kind = switch folder {
                    case .downloads: "old installers"
                    case .xcode: "old build data"
                    case .lmStudio, .huggingFace: "models · May be unique"
                    default: "caches"
                    }
                    Text("\(bytes(review)) to review · \(kind)").foregroundStyle(Color.ocean)
                } else if [.runs, .worktrees, .lima, .colima, .docker, .ollama].contains(folder) {
                    Text("Managed data · Inspect only").foregroundStyle(.secondary)
                } else {
                    Text(item.reviewBytes == nil ? "No verified estimate" : "No candidates found").foregroundStyle(.secondary)
                }
            }
            Spacer()
            Text(bytes(item.reading.bytes)).font(.body.weight(.semibold)).monospacedDigit()
            if folder.managed && trends.includeResources && trends.recording && trends.watching.contains(folder) {
                EnvironmentGrowthButton(trends: trends, folder: folder, from: item.previous?.date, to: item.reading.date)
            } else {
                Button(folder.reviewTitle) { folder.review(in: workspace, home: trends.home) }
                    .accessibilityLabel("Review \(folder.name) in \(folder.reviewTitle)")
                    .disabled(workspace.locked)
            }
        }
    }
}
