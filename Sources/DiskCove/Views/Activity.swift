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
                if let outcome = workspace.lastOutcome {
                    completion(outcome)
                }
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

    private func completion(_ outcome: CleanupOutcome) -> some View {
        let issue = outcome.failed > 0
        let color = issue ? Color.orange : .teal
        let count = outcome.completed.formatted()
        let amount = outcome.amount.map(bytes)
        let title: String = switch outcome.kind {
        case _ where outcome.completed == 0: "No changes confirmed"
        case .trash: "\(count) \(outcome.completed == 1 ? "item" : "items") moved to Trash"
        case .cloud: "\(count) local \(outcome.completed == 1 ? "download" : "downloads") removed"
        case .docker: "Docker prune complete"
        case .restore: "File restored"
        default: "Completed"
        }
        let detail: String = switch outcome.kind {
        case _ where outcome.completed == 0: "Check the errors below before trying again."
        case .trash: "Trash still uses space. Restore eligible files below or in Finder."
        case .cloud: "Originals remain in iCloud. Open them in Finder to download again."
        case .docker: "Docker reports space reclaimed inside its VM. Mac free space may differ."
        case .restore: "The file is back in its original folder."
        default: ""
        }
        return HStack(spacing: 12) {
            Image(systemName: issue ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                .font(.title).foregroundStyle(color).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 5) {
                HStack {
                    Text(title).font(.title3.bold())
                    if let amount { Text("· \(amount)").font(.headline).monospacedDigit() }
                }
                Text(detail).font(.callout).foregroundStyle(.secondary)
            }.fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 4)
            if issue {
                Button("\(outcome.failed.formatted()) failed") { filter = .failed; search = "" }
                    .help("Show all failed actions in Activity")
            } else if outcome.kind == .trash {
                Button("Review Trash") { workspace.page = .trash }.disabled(workspace.locked)
            }
            Button { workspace.lastOutcome = nil } label: {
                Image(systemName: "xmark").frame(width: 22, height: 22)
            }.buttonStyle(.borderless).accessibilityLabel("Dismiss result")
        }
        .padding(14).background(color.opacity(0.10), in: RoundedRectangle(cornerRadius: 14))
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
