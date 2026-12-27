import CoveCore
import SwiftUI

struct StorageInvestigationPanel: View {
    let trends: StorageTrends
    let start: Date
    let days: Int
    @Environment(Workspace.self) private var workspace
    @State private var expanded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label("What’s taking up space?", systemImage: "chart.bar.xaxis").font(.headline)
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
            if let phase = trends.investigating {
                Text(phase).lineLimit(1).truncationMode(.middle)
            } else if let report = trends.investigation {
                results(report)
            } else {
                Text("Rank Downloads, Movies, developer storage, models, app caches and tracked folders. macOS may ask for access. Nothing is removed or added to tracking.")
                    .foregroundStyle(.secondary)
            }
        }
        .font(.callout).fixedSize(horizontal: false, vertical: true).padding(16).panel()
    }

    @ViewBuilder private func results(_ report: StorageInvestigation) -> some View {
        let items = report.items.filter { $0.reading.bytes > 0 || ($0.previous?.bytes ?? 0) > 0 }
        if items.isEmpty {
            Text("No measurable data in the checked folders. Use Space Explorer to check a different location.")
        } else {
            Text("Largest first · \(report.date.formatted(date: .abbreviated, time: .shortened)) · Changes use the first comparable reading in the last \(days) days.")
                .foregroundStyle(.secondary)
            ForEach(items.prefix(expanded ? items.count : 4)) { item in
                Divider()
                row(item)
            }
            if items.count > 4 {
                Button(expanded ? "Show fewer" : "Show all \(items.count) folders") { expanded.toggle() }
                    .buttonStyle(.link)
            }
            Text("A large folder may predate the alert. Sizes can overlap. Only the listed candidates have a cleanup estimate. Review before moving anything to Trash.")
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
                    let kind = folder == .downloads ? "old installers" : "old build data"
                    Text("\(bytes(review)) of \(kind) to review").foregroundStyle(Color.ocean)
                } else if [.runs, .worktrees, .lima, .colima, .docker].contains(folder) {
                    Text("Managed data · Inspect only").foregroundStyle(.secondary)
                }
            }
            Spacer()
            Text(bytes(item.reading.bytes)).font(.body.weight(.semibold)).monospacedDigit()
            Button(folder.reviewTitle) { folder.review(in: workspace, home: trends.home) }
                .accessibilityLabel("Review \(folder.name) in \(folder.reviewTitle)")
                .disabled(workspace.locked)
        }
    }
}
