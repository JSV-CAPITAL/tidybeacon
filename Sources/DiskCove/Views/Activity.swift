import SwiftUI
import CoveCore

struct Activity: View {
    let workspace: Workspace
    let reserve: StorageReserve
    @State private var showingTasks = false
    @State private var search = ""
    @State private var clearing = false
    @State private var confirmingDismissal = false
    @State private var latestOnly = false
    @State private var recoveryTab: CleanupRecoveryReview.Tab?
    @State private var filter = Filter.all

    private enum Filter: String, CaseIterable {
        case all = "All", trash = "Moved to Trash", updates = "Updates", failed = "Failed"
    }

    var body: some View {
        if let history = workspace.history, workspace.showingRecovery {
            RecoveryCenter(workspace: workspace, history: history, latestOnly: $latestOnly)
        } else if let history = workspace.history {
            let restored = Set(history.records.compactMap(\.restoredID))
            let deleted = Set(history.records.compactMap(\.deletedID))
            VStack(alignment: .leading, spacing: 14) {
                CleanupGoalStatus(workspace: workspace, reserve: reserve)
                if let tasks = history.itinerary {
                    Button("Smart Care plan · Review progress and remaining tasks…") {
                        showingTasks = true
                    }.disabled(workspace.locked)
                    .sheet(isPresented: $showingTasks) {
                        TaskDashboard(workspace: workspace, history: history, tasks: tasks)
                    }
                }
                TrashInterruptionReview(workspace: workspace)
                if let pending = history.interrupted {
                    interruption(pending)
                }
                if let session = workspace.cleanupSession {
                    CleanupCompletion(workspace: workspace, history: history, session: session, latestOnly: $latestOnly)
                } else if let run = workspace.lastRun {
                    runSummary(run)
                }
                if workspace.cleanupSession == nil, let outcome = workspace.lastOutcome {
                    completion(outcome)
                }
                TimelineView(.periodic(from: .now, by: 60)) { _ in
                    let untouched = history.remaining.reduce(0) { $0 + $1.remaining }
                    let blocked = history.cleanupRetries.reduce(0) { $0 + $1.count }
                    if untouched + blocked > 0 || history.records.contains(where: { ($0.kind == .trash || $0.kind == .restore) && !$0.failed }) {
                        HStack {
                            Button("Cleanup Review…") { recoveryTab = .completed }
                            Spacer()
                            if blocked > 0 {
                                Button("Retry Skipped Items (\(blocked))…") { recoveryTab = .blocked }
                            }
                            if untouched > 0 {
                                Button(workspace.queueFilter == .init() ? "Review Next Batch…" : "Review Next Match…") {
                                    if let next = history.remaining.lazy.flatMap({ $0.groups }).compactMap({ $0.matching(workspace.queueFilter) }).first?.pages.first {
                                        workspace.reviewSkippedItems(next, remaining: true)
                                    } else { recoveryTab = .untouched }
                                }.help("Recheck up to 100 items in the current queue view. Confirmation is still required.")
                                Button("Review Remaining (\(untouched))…") { recoveryTab = .untouched }
                            }
                        }.disabled(workspace.locked)
                    }
                }
                HStack {
                    Label("Last 30 days", systemImage: "clock.arrow.circlepath").font(.title2.bold())
                    Spacer()
                    if workspace.pendingUpdates.count > 0 {
                        Button("Updates (\(workspace.pendingUpdates.count))…") { workspace.page = .updates }
                    }
                    Button("Recovery Center") {
                        latestOnly = false
                        workspace.showingRecovery = true
                    }.disabled(workspace.locked)
                    Button("Clear History…") { clearing = true }
                        .disabled(!history.canClear || workspace.locked)
                }
                Text("TidyBeacon keeps up to 10,000 entries on this Mac. Open Recovery Center to put back eligible files and folders by cleanup.")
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
                    results(history.records, restored: restored, deleted: deleted)
                }
            }.sheet(item: $recoveryTab) { tab in
                CleanupRecoveryReview(workspace: workspace, history: history, tab: tab)
            }.confirmationDialog("Clear all activity history?", isPresented: $clearing, titleVisibility: .visible) {
                Button("Clear History", role: .destructive) { workspace.clearHistory() }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("This forgets saved paths, pending deletion reviews, skipped items and recovery options. Files in Trash and staging folders stay in place. Check unresolved items in Finder first.")
            }
        } else { ProgressView("Loading activity…") }
    }

    private func interruption(_ pending: InterruptedCleanup) -> some View {
        let page = pending.source == "Startup Items" ? Page.startup : Page(rawValue: pending.source) ?? .overview
        return HStack(spacing: 12) {
            Image(systemName: "pause.circle.fill").font(.title).foregroundStyle(.orange)
            VStack(alignment: .leading, spacing: 4) {
                Text("Interrupted cleanup · \(page.rawValue)").font(.headline)
                Text("\(pending.recorded) of \(pending.planned) results saved. Nothing was repeated. Use Review Remaining where available. Otherwise scan again.")
                    .font(.callout).fixedSize(horizontal: false, vertical: true)
                if let review = pending.review {
                    Text(review.path).font(.caption).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                    switch review.outcome {
                    case .verified:
                        Text("Matched the last move in Trash on reopening. Review the receipt before putting it back.")
                        Button("Review in Recovery Center") {
                            latestOnly = false
                            workspace.showingRecovery = true
                        }.disabled(workspace.locked)
                    case .atSource:
                        Text("The original was still in place on reopening. No receipt was added.")
                    case .uncertain:
                        Text("Couldn’t verify this move. Check the original location and Trash in Finder. No receipt was added.")
                            .foregroundStyle(.orange)
                        Button("Review Trash") { workspace.page = .trash }.disabled(workspace.locked)
                    }
                } else if pending.recorded < pending.planned {
                    Text("Check Trash and original locations for unconfirmed changes.").font(.callout)
                }
            }
            Spacer()
            Button(page == .activity ? "Review Trash" : "Open \(page.rawValue)") {
                workspace.page = page == .activity ? .trash : page
            }
            Button {
                if pending.review?.outcome == .uncertain { confirmingDismissal = true }
                else { workspace.dismissInterruption() }
            } label: { Image(systemName: "xmark") }
            .accessibilityLabel("Dismiss interrupted cleanup notice").buttonStyle(.borderless)
            .disabled(workspace.locked)
            .confirmationDialog("Have you reviewed the unconfirmed move?", isPresented: $confirmingDismissal, titleVisibility: .visible) {
                Button("Reviewed · Dismiss Notice") { workspace.dismissInterruption() }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("This removes the reminder only. TidyBeacon cannot restore the unconfirmed item.")
            }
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
        case .restore: "\(count) \(outcome.completed == 1 ? "item" : "items") restored"
        default: "Completed"
        }
        let detail: String = switch outcome.kind {
        case .upgrade: "Review each result below. Check the installation source before retrying an unconfirmed update."
        case _ where outcome.completed == 0 && outcome.failed > 0: "Check the errors below before trying again."
        case _ where outcome.completed == 0 && !workspace.cleanupRetries.isEmpty: "Review the skipped items below."
        case _ where outcome.completed == 0: "Scan again to review the remaining files."
        case .trash: "Trash still uses space. Review recovery options before emptying it."
        case .permanent: "Deleted files cannot be restored. The free-space reading covers your Mac, excluding external drives."
        case .cloud: "Originals remain in iCloud. Open them in Finder to download again."
        case .docker: "Docker reports space reclaimed inside its VM. Mac free space may differ."
        case .restore: outcome.completed == 1 ? "The item is back in its original folder." : "Restored items are back in their original folders."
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
                    ForEach(outcome.appCaches) { cache in
                        Text("\((cache.id as NSString).lastPathComponent) · \(cache.count) caches in Trash · \(cache.allocated.map { bytes($0) } ?? "size unknown")")
                            .font(.callout).help(cache.id)
                    }
                    if !outcome.appCaches.isEmpty {
                        Text("Trash still uses space. The measured change covers the whole volume. Review individual items in Recovery Center.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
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
            }
            Button { workspace.lastOutcome = nil } label: {
                Image(systemName: "xmark").frame(width: 22, height: 22)
            }.buttonStyle(.borderless).accessibilityLabel("Dismiss result")
        }
        .padding(14).background(color.opacity(0.10), in: RoundedRectangle(cornerRadius: 14))
    }

    @ViewBuilder private func results(_ records: [ActivityRecord], restored: Set<UUID>, deleted: Set<UUID>) -> some View {
        let term = search.trimmingCharacters(in: .whitespacesAndNewlines)
        let reasons = Dictionary(workspace.cleanupRetries.flatMap(\.items).map { ($0.id, $0.reason) },
                                 uniquingKeysWith: { first, _ in first })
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
                            } else if let reason = item.fileUseFailure ?? (reasons[item.id] ?? nil) {
                                Label("Skipped · \(reason.localizedDescription)", systemImage: "pause.circle")
                                    .foregroundStyle(.orange).textSelection(.enabled)
                            } else if item.failed {
                                Label(item.failure ?? "Operation failed", systemImage: "exclamationmark.triangle")
                                    .foregroundStyle(.orange).textSelection(.enabled)
                            } else if let receipt = item.recovery, deleted.contains(receipt.id) {
                                Label("Moved to Trash · Permanently deleted", systemImage: "trash.slash")
                                    .foregroundStyle(.secondary)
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
        case .photos: "Removed in Apple Photos · Check Recently Deleted in Photos for recovery."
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
            Label(available == false ? "Moved to Trash · Check Recovery Center for details." : "Moved to Trash",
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

private struct TaskDashboard: View {
    let workspace: Workspace
    let history: ActivityHistory
    let tasks: CareItinerary
    @Environment(\.dismiss) private var dismiss
    @State private var forgetting = false
    @State private var disk = Disk()

    var body: some View {
        let batch = history.remaining.first { $0.id == tasks.batch }
        VStack(alignment: .leading, spacing: 14) {
            Text("Smart Care plan").font(.title.bold())
            Text("Saved \(tasks.date.formatted()) · Expires after seven days. Each step needs a fresh review. Check uncertain tasks manually.")
            HStack {
                if let delta = tasks.change(disk?.reading) {
                    Text("Free space since planning · \(delta < 0 ? "−" : "+")\(bytes(abs(delta)))")
                } else { Text("Space change unavailable") }
                Button("Measure Again") { disk = Disk() }
            }
            Text("Other disk activity affects this reading. Items in Trash still occupy space.").foregroundStyle(.secondary)
            if tasks.files > 0 {
                Text("Cleanup · \(tasks.files) planned · \(tasks.moved) moved · \(tasks.blocked) blocked · \(tasks.uncertain) uncertain")
                if let group = batch?.groups.first?.pages.first {
                    Button("Review Next Batch… (\(batch?.remaining ?? 0) remaining)") {
                        dismiss()
                        workspace.reviewSkippedItems(group, remaining: true)
                    }
                } else if tasks.files > tasks.moved + tasks.blocked + tasks.uncertain {
                    Text("Other selections were forgotten or are unavailable. Check Activity.").foregroundStyle(.orange)
                }
            }
            List(tasks.steps) { step in
                HStack {
                    Text(step.title)
                    Spacer()
                    Text(step.state.rawValue).foregroundStyle(.secondary)
                    if step.state == .pending {
                        Button(step.kind == .upgrade ? "Check Online & Review…" : "Recheck & Review…") {
                            dismiss()
                            workspace.reviewStep(step)
                        }
                    }
                }.padding(.vertical, 4)
            }
            Text("Online checks use enabled App Updates sources. Changed or missing offers require a new review in App Updates.").font(.callout)
            HStack {
                Button("Forget Plan…") { forgetting = true }
                    .confirmationDialog("Forget remaining plan reminders? Files and activity receipts stay in place.",
                                        isPresented: $forgetting, titleVisibility: .visible) {
                        Button("Forget Plan", role: .destructive) { dismiss(); workspace.forgetTasks() }
                    }
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
            }
        }.padding(22).frame(width: 620, height: 480)
    }
}
