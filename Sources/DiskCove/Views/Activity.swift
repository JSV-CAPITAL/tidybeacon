import SwiftUI
import CoveCore

struct Activity: View {
    let workspace: Workspace
    @State private var search = ""
    @State private var clearing = false
    @State private var choosingRecovery = false
    @State private var filter = Filter.all

    private enum Filter: String, CaseIterable {
        case all = "All", trash = "Moved to Trash", updates = "Updates", failed = "Failed"
    }

    var body: some View {
        if let history = workspace.history, choosingRecovery {
            RecoveryPicker(workspace: workspace, history: history) { choosingRecovery = false }
        } else if let history = workspace.history {
            let restored = Set(history.records.compactMap(\.restoredID))
            VStack(alignment: .leading, spacing: 14) {
                if let pending = history.interrupted {
                    interruption(pending)
                }
                if let run = workspace.lastRun {
                    runSummary(run)
                }
                if let outcome = workspace.lastOutcome {
                    completion(outcome)
                }
                HStack {
                    Label("Last 30 days", systemImage: "clock.arrow.circlepath").font(.title2.bold())
                    Spacer()
                    if history.records.contains(where: { $0.recovery.map { !restored.contains($0.id) } == true }) {
                        Button("Put Back Files…") { choosingRecovery = true }.disabled(workspace.locked)
                    }
                    Button("Clear History…") { clearing = true }
                        .disabled(!history.canClear || workspace.locked)
                }
                Text("TidyBeacon keeps up to 10,000 entries on this Mac. Use Put Back for eligible files still in Trash.")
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
                    results(history.records, restored: restored)
                }
            }.confirmationDialog("Clear all activity history?", isPresented: $clearing, titleVisibility: .visible) {
                Button("Clear History", role: .destructive) { workspace.clearHistory() }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("This removes saved paths and Put Back options from TidyBeacon. Files in Trash stay there and can still be restored through Finder.")
            }
        } else { ProgressView("Loading activity…") }
    }

    private func interruption(_ pending: InterruptedCleanup) -> some View {
        let page = Page(rawValue: pending.source) ?? .overview
        return HStack(spacing: 12) {
            Image(systemName: "pause.circle.fill").font(.title).foregroundStyle(.orange)
            VStack(alignment: .leading, spacing: 4) {
                Text("Interrupted cleanup · \(page.rawValue)").font(.headline)
                Text("\(pending.recorded) of \(pending.planned) results saved. Check Trash and original locations for unconfirmed changes. Scan again to review remaining items.")
                    .font(.callout).fixedSize(horizontal: false, vertical: true)
            }
            Spacer()
            Button(page == .activity ? "Review Trash" : "Open \(page.rawValue)") {
                workspace.page = page == .activity ? .trash : page
            }
            Button { workspace.dismissInterruption() } label: { Image(systemName: "xmark") }
                .accessibilityLabel("Dismiss interrupted cleanup notice").buttonStyle(.borderless)
        }.padding(14).background(Color.orange.opacity(0.10), in: RoundedRectangle(cornerRadius: 14))
    }

    private func space(before: Int64?, after: Int64?, change: Int64?) -> some View {
        let delta = change.map { $0 == 0 ? "unchanged" : ($0 > 0 ? "+" : "−") + bytes(abs($0)) } ?? "unavailable"
        let readings = before.flatMap { start in after.map { "\(bytes(start)) → \(bytes($0))" } }
        return Text("Free on Mac · \(readings ?? "unavailable") (\(delta)). Includes other disk activity.")
            .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }

    @State private var showingDetails = false

    private func runSummary(_ run: CareOutcome) -> some View {
        let remaining = run.failed > 0 || run.skipped > 0 || !run.outstanding.isEmpty
        let color: Color = remaining ? .orange : .teal
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label("\(run.completed.formatted()) completed · \(run.failed) failed · \(run.skipped) skipped",
                      systemImage: remaining ? "exclamationmark.circle" : "checkmark.circle.fill")
                    .font(.headline).foregroundStyle(color)
                Spacer()
                if remaining {
                    Button("Follow Up") { showingDetails.toggle() }
                        .popover(isPresented: $showingDetails) {
                            VStack(alignment: .leading, spacing: 10) {
                                Text("Still to review").font(.headline)
                                if run.failed + run.skipped > 0 {
                                    Text("Unstarted tasks stay unchanged. Check Activity for failures and skipped updates.")
                                }
                                ForEach(run.outstanding, id: \.self) { Text($0) }
                                Text("Run a new scan to verify the current state.").foregroundStyle(.secondary)
                            }.fixedSize(horizontal: false, vertical: true).padding(18).frame(width: 335)
                        }
                }
                if run.moved > 0 { Button("Review Trash") { workspace.page = .trash } }
                Button { workspace.lastRun = nil } label: { Image(systemName: "xmark") }
                    .buttonStyle(.borderless).accessibilityLabel("Dismiss results")
            }
            let amount = run.allocation.map { " (\(bytes($0)))" } ?? ""
            let apps = run.updated == 1 ? "1 app updated" : "\(run.updated) apps updated"
            let tasks = run.maintained == 1 ? "1 maintenance task" : "\(run.maintained) maintenance tasks"
            Text("\(run.moved) moved to Trash\(amount) · \(apps) · \(tasks) completed")
                .monospacedDigit().fixedSize(horizontal: false, vertical: true)
            space(before: run.freeBefore, after: run.freeAfter, change: run.freeSpaceChange)
        }.padding(14).background(color.opacity(0.10), in: RoundedRectangle(cornerRadius: 14))
    }

    private func completion(_ outcome: CleanupOutcome) -> some View {
        let issue = outcome.failed > 0 || outcome.skipped > 0
        let color = issue ? Color.orange : .teal
        let count = outcome.completed.formatted()
        let amount = outcome.amount.map(bytes)
        let title: String = switch outcome.kind {
        case _ where outcome.completed == 0: "No changes confirmed"
        case .trash: "\(count) \(outcome.completed == 1 ? "item" : "items") moved to Trash"
        case .cloud: "\(count) local \(outcome.completed == 1 ? "download" : "downloads") removed"
        case .permanent: "\(count) \(outcome.completed == 1 ? "file" : "files") permanently deleted"
        case .docker: "Docker prune complete"
        case .upgrade: "\(count) \(outcome.completed == 1 ? "app" : "apps") updated"
        case .restore: "\(count) \(outcome.completed == 1 ? "file" : "files") restored"
        default: "Completed"
        }
        let detail: String = switch outcome.kind {
        case .upgrade: "Review each result below. Check the installation source before retrying an unconfirmed update."
        case _ where outcome.completed == 0 && outcome.failed > 0: "Check the errors below before trying again."
        case _ where outcome.completed == 0: "Scan again to review the remaining files."
        case .trash: "Trash still uses space. Restore eligible files below or in Finder."
        case .permanent: "Deleted files cannot be restored. The free-space reading covers your Mac, excluding external drives."
        case .cloud: "Originals remain in iCloud. Open them in Finder to download again."
        case .docker: "Docker reports space reclaimed inside its VM. Mac free space may differ."
        case .restore: outcome.completed == 1 ? "The file is back in its original folder." : "Files are back in their original folders."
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
                if outcome.kind == .upgrade && issue {
                    Button("Review Remaining Updates…") { workspace.page = .updates }
                        .help("Run a fresh check before selecting updates again.")
                } else if outcome.kind != .upgrade {
                    space(before: outcome.freeBefore, after: outcome.freeAfter, change: outcome.freeSpaceChange)
                }
            }.fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 4)
            if outcome.skipped > 0 {
                Text("\(outcome.skipped.formatted()) skipped").foregroundStyle(.secondary).fixedSize()
            }
            if outcome.failed > 0 {
                Button("\(outcome.failed.formatted()) failed") { filter = .failed; search = "" }
                    .help("Show all failed actions in Activity")
            } else if outcome.kind == .trash && outcome.completed > 0 {
                Button("Review Trash") { workspace.page = .trash }.disabled(workspace.locked)
            }
            Button { workspace.lastOutcome = nil } label: {
                Image(systemName: "xmark").frame(width: 22, height: 22)
            }.buttonStyle(.borderless).accessibilityLabel("Dismiss result")
        }
        .padding(14).background(color.opacity(0.10), in: RoundedRectangle(cornerRadius: 14))
    }

    @ViewBuilder private func results(_ records: [ActivityRecord], restored: Set<UUID>) -> some View {
        let term = search.trimmingCharacters(in: .whitespacesAndNewlines)
        let matches = records.filter { record in
            if filter == .failed && !record.failed { return false }
            if filter == .updates && record.kind != .upgrade { return false }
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
                            if let reason = item.updateSkip {
                                Label("Skipped · \(reason)", systemImage: "forward.end").foregroundStyle(.secondary)
                            } else if item.failed {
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
        case .permanent: "Permanently deleted from Trash"
        case .definitions: "ClamAV signatures updated"
        case .startupOn: "Startup enabled"
        case .startupOff: "Startup disabled"
        case .upgrade: "Update verified"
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
                Button("Put Back…") { workspace.toolRequest = ToolRequest(action: .restore([receipt])) }
                    .disabled(workspace.locked).accessibilityHint(receipt.original.lastPathComponent)
            }
        }.task(id: receipt.id) {
            if receipt.isIgnored(by: workspace.ignored) { available = false }
            else { available = await receipt.isAvailable() }
        }
    }
}

private struct RecoveryPicker: View {
    let workspace: Workspace
    let history: ActivityHistory
    let back: () -> Void
    @State private var latestOnly = true

    var body: some View {
        let latest = history.records.first(where: { $0.kind == .trash })?.cleanupID
        let scope = latestOnly ? latest : nil
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Button(action: back) { Label("Activity", systemImage: "chevron.left") }
                Spacer()
                if latest != nil {
                    Picker("Show", selection: $latestOnly) {
                        Text("Latest cleanup").tag(true)
                        Text("All activity").tag(false)
                    }.labelsHidden().pickerStyle(.segmented).fixedSize()
                }
            }
            Text("Put Back Files").font(.title2.bold())
            Text("Choose files still in Trash with an available original location. For folders, missing files or name conflicts, check Finder.")
                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Inspection(title: "Checking files in Trash…", load: { [history, ignored = workspace.ignored] in
                try history.recoverable(cleanupID: scope, ignoring: ignored)
            }) { records in
                RecoveryRows(workspace: workspace, records: records)
            }.id(scope)
        }
    }
}

private struct RecoveryRows: View {
    let workspace: Workspace
    let records: [ActivityRecord]
    @State private var selected: [URL: UUID] = [:]

    var body: some View {
        if records.isEmpty {
            ContentUnavailableView("No eligible files", systemImage: "trash",
                description: Text("Check Trash in Finder if you still need to restore an item."))
        } else {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 12) {
                    ForEach(records) { record in
                        if let file = record.recovery {
                            HStack {
                                Toggle(isOn: Binding(get: { selected[file.original] == file.id }, set: { on in
                                    selected[file.original] = on ? file.id : nil
                                })) {
                                    VStack(alignment: .leading, spacing: 4) {
                                        Text(record.title).font(.headline)
                                        Text(shortPath(file.original)).foregroundStyle(.secondary).font(.callout)
                                    }.lineLimit(1).truncationMode(.middle).help(file.original.path)
                                }.toggleStyle(.checkbox)
                                Spacer()
                                if let size = record.bytes { Text(bytes(size)).monospacedDigit() }
                                Text(record.date, format: .dateTime.month().day().hour().minute())
                                    .foregroundStyle(.secondary).font(.callout).fixedSize()
                                RevealButton(url: file.trashed)
                            }
                            Divider()
                        }
                    }
                }.padding(16)
            }.panel()
            let files = records.compactMap(\.recovery)
            let unique = Set(files.map(\.original)).count == files.count
            if !unique {
                Text("Some files share an original location. Choose one version per location.")
                    .foregroundStyle(.secondary).font(.callout)
            }
            HStack {
                Button("Select All") {
                    selected = Dictionary(files.map { ($0.original, $0.id) }, uniquingKeysWith: { first, _ in first })
                }.disabled(!unique || selected.count == files.count)
                Button("Clear") { selected.removeAll() }.disabled(selected.isEmpty)
                Spacer()
                Button("Review Put Back (\(selected.count.formatted()))") {
                    let batch = files.filter { selected[$0.original] == $0.id }
                    workspace.toolRequest = ToolRequest(action: .restore(batch))
                }.buttonStyle(.borderedProminent).disabled(selected.isEmpty || workspace.locked)
            }
        }
    }
}
