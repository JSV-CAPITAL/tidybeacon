import SwiftUI
import CoveCore

struct GuidedUpdates: View {
    let workspace: Workspace
    @Environment(\.dismiss) private var dismiss
    @State private var rechecking = false

    var body: some View {
        let rows = workspace.visibleUpdates?.rows.filter { $0.manualChannel != nil } ?? []
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("Guided updates").font(.title2.bold())
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
            }
            Text("Install using the source below. Track saves the app path and target on this Mac and checks the installed version for ten minutes. Recheck & Review resumes saved checks after a restart.")
                .fixedSize(horizontal: false, vertical: true).foregroundStyle(.secondary)
            if rows.isEmpty {
                ContentUnavailableView("No manual updates to review", systemImage: "checkmark.circle")
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 12) {
                        ForEach(UpdateRow.ManualChannel.allCases, id: \.self) { channel in
                            let group = rows.filter { $0.manualChannel == channel }
                            if !group.isEmpty {
                                Text("\(channel.rawValue) (\(group.count))").font(.headline).foregroundStyle(Color.ocean)
                                ForEach(group) { row in entry(row, channel: channel) }
                            }
                        }
                    }
                }
            }
            Divider()
            if let note = workspace.verificationNote { Text(note).lineLimit(2).help(note) }
            HStack {
                Text("\(workspace.pendingUpdates.manualCount) tracked").foregroundStyle(.secondary)
                Spacer()
                if rechecking { ProgressView().controlSize(.small) }
                Button("Check Tracked Versions") {
                    rechecking = true
                    Task {
                        workspace.resumeTracking(rows)
                        await workspace.verifyHandoffs()
                        rechecking = false
                    }
                }.disabled(rechecking || !rows.contains(where: workspace.pendingUpdates.tracking))
            }
        }.padding(22).frame(width: 600, height: 500)
    }

    private func entry(_ row: UpdateRow, channel: UpdateRow.ManualChannel) -> some View {
        let tracked = workspace.pendingUpdates.tracking(row)
        return VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(row.app.name).bold().lineLimit(1)
                Text("\(row.app.version) → \(row.offeredVersion ?? "Unknown")").lineLimit(1)
                Spacer()
                if tracked {
                    Button("Stop Tracking") {
                        workspace.pendingUpdates.forget(row)
                        workspace.verifyingUpdates.remove(row.id)
                        if workspace.verifyingUpdates.isEmpty { workspace.endVerification() }
                    }
                } else {
                    Button("Track") { workspace.trackManual(row) }
                        .disabled(!workspace.pendingUpdates.canTrack(row))
                        .help("Only one target per application can be saved. Check remaining updates for existing targets.")
                }
                if let url = row.release?.destination ?? row.catalog?.publisherURL {
                    Button(channel == .store ? "App Store ↗" : "Publisher ↗") { workspace.openUpdate(url, for: row) }
                } else {
                    Button("Show in Finder") { reveal(row.id) }
                }
            }
            Text(shortPath(row.id)).font(.caption).foregroundStyle(.secondary).lineLimit(1).help(row.id.path)
            if let reason = row.manualUpdateReason {
                Text(reason).font(.callout).fixedSize(horizontal: false, vertical: true)
            }
            if tracked, let target = workspace.pendingUpdates.manualTarget(row) {
                Label("Tracking version \(target) or later", systemImage: "clock").foregroundStyle(Color.ocean)
            }
        }.padding(12).panel().disabled(workspace.locked)
    }
}
