import SwiftUI
import CoveCore

struct InventoryButton: View {
    let coverage: AppInventoryCoverage
    @State private var showing = false

    var body: some View {
        Button("App coverage…") { showing = true }
            .buttonStyle(.link)
            .popover(isPresented: $showing) {
                ScrollView {
                    InventoryDetails(coverage: coverage).padding(16)
                }.frame(width: 390, height: 310)
            }
    }
}

struct InventoryDetails: View {
    let coverage: AppInventoryCoverage
    var showIssues = true

    var body: some View {
        LazyVStack(alignment: .leading, spacing: 12) {
            Text("App discovery").font(.headline)
            Text("Both Applications folders and one level of local vendor folders. Hidden entries, linked folders and embedded apps are outside this scope.")
                .foregroundStyle(.secondary)
            Text("\(coverage.readOnly.count) read-only · \(coverage.protectedApps.count) protected · \(coverage.excluded.count) excluded · \(coverage.issues.count) skipped")
                .font(.callout.weight(.medium))
            if showIssues { list("Unsupported or inaccessible", coverage.issues) }
            list("Included for inspection only", coverage.readOnly)
            ProtectedAppList(apps: coverage.protectedApps)
            list("Excluded by policy or Ignore List", coverage.excluded)
        }.fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder private func list(_ label: String, _ entries: [BackgroundIssue]) -> some View {
        if !entries.isEmpty {
            Text(label).font(.headline)
            ForEach(entries, id: \.url) { item in
                VStack(alignment: .leading, spacing: 3) {
                    Text(shortPath(item.url)).textSelection(.enabled)
                    Text(item.reason).foregroundStyle(.secondary)
                }
            }
        }
    }
}
