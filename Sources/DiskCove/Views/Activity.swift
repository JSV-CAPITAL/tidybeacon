import SwiftUI
import CoveCore

struct Activity: View {
    let workspace: Workspace
    @State private var search = ""
    @State private var clearing = false
    @State private var filter = Filter.all

    private enum Filter: String, CaseIterable {
        case all = "All", trash = "Moved to Trash", failed = "Failed"
    }

    var body: some View {
        if let history = workspace.history {
            VStack(alignment: .leading, spacing: 14) {
                HStack {
                    Label("Last 30 days", systemImage: "clock.arrow.circlepath").font(.title2.bold())
                    Spacer()
                    Button("Clear History…") { clearing = true }
                        .disabled(!history.canClear || workspace.locked)
                }
                Text("DiskCove keeps up to 10,000 entries on this Mac. Use Put Back for eligible files still in Trash.")
                    .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                if let warning = history.warning {
                    Label(warning, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if history.records.isEmpty {
                    ContentUnavailableView("No recent activity", systemImage: "clock",
                        description: Text("Cleanup results, restores, app updates and settings changes will appear here."))
                } else {
                    HStack {
                        Picker("Show", selection: $filter) {
                            ForEach(Filter.allCases, id: \.self) { Text($0.rawValue) }
                        }.pickerStyle(.segmented).labelsHidden().fixedSize()
                        Spacer()
                        TextField("Search name or path", text: $search)
                            .textFieldStyle(.roundedBorder).frame(maxWidth: 250)
                    }
                    results(history.records)
                }
            }.confirmationDialog("Clear all activity history?", isPresented: $clearing, titleVisibility: .visible) {
                Button("Clear History", role: .destructive) { workspace.clearHistory() }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("This removes saved paths and Put Back options from DiskCove. Files in Trash stay there and can still be restored through Finder.")
            }
        } else { ProgressView("Loading activity…") }
    }

    @ViewBuilder private func results(_ records: [ActivityRecord]) -> some View {
        let restored = Set(records.compactMap(\.restoredID))
        let term = search.trimmingCharacters(in: .whitespacesAndNewlines)
        let matches = records.filter { record in
            if filter == .failed && !record.failed { return false }
            if filter == .trash && (record.kind != .trash || record.failed) { return false }
            return term.isEmpty || record.title.localizedCaseInsensitiveContains(term)
                || record.detail?.localizedCaseInsensitiveContains(term) == true
        }
        if matches.isEmpty {
            ContentUnavailableView("No matching activity", systemImage: "magnifyingglass",
                description: Text("Try another filter or search."))
        } else {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 12) {
                    ForEach(matches) { item in
                        VStack(alignment: .leading, spacing: 5) {
                            HStack {
                                Text(item.title).font(.headline).lineLimit(1).truncationMode(.middle).help(item.title)
                                Spacer()
                                if let size = item.bytes { Text(bytes(size)).monospacedDigit() }
                                Text(item.date, format: .dateTime.month().day().year().hour().minute())
                                    .foregroundStyle(.secondary).font(.callout).fixedSize()
                            }
                            if let detail = item.detail {
                                Text((detail as NSString).abbreviatingWithTildeInPath)
                                    .lineLimit(1).truncationMode(.middle).help(detail).textSelection(.enabled)
                                    .font(.callout).foregroundStyle(.secondary)
                            }
                            if item.failed {
                                Label(item.failure ?? "Operation failed", systemImage: "exclamationmark.triangle")
                                    .foregroundStyle(.orange).textSelection(.enabled)
                            } else if let receipt = item.recovery, !restored.contains(receipt.id) {
                                RecoveryAction(receipt: receipt, workspace: workspace)
                            } else {
                                Label(item.recovery == nil ? status(item.kind) : "Moved to Trash · Restored",
                                      systemImage: "checkmark.circle").foregroundStyle(.secondary)
                            }
                        }
                        Divider()
                    }
                }.padding(16)
            }.panel()
        }
    }

    private func status(_ kind: ActivityRecord.Kind) -> String {
        switch kind {
        case .trash: "Moved to Trash · Check Finder to restore"
        case .restore: "Restored to the original folder"
        case .cloud: "Local download removed. Open in Finder to download again."
        case .docker: "Space reclaimed as reported by Docker"
        case .privacy: "macOS accepted the reset request. The app may ask again."
        case .startupOn: "Startup enabled"
        case .startupOff: "Startup disabled"
        case .upgrade: "Updated with Homebrew"
        }
    }
}

private struct RecoveryAction: View {
    let receipt: TrashRecovery
    let workspace: Workspace
    @State private var available: Bool?

    var body: some View {
        HStack {
            Label(available == false ? "Moved to Trash · Put Back unavailable. Check Finder." : "Moved to Trash",
                  systemImage: "checkmark.circle").foregroundStyle(.secondary)
            Spacer()
            if available == true {
                Button("Put Back…") { workspace.toolRequest = ToolRequest(action: .restore(receipt)) }
                    .disabled(workspace.locked).accessibilityHint(receipt.original.lastPathComponent)
            }
        }.task(id: receipt.id) { available = await receipt.isAvailable() }
    }
}
