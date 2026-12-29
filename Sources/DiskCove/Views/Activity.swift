import SwiftUI
import CoveCore

struct Activity: View {
    let workspace: Workspace
    @State private var search = ""
    @State private var clearing = false
    @State private var confirmingDismissal = false
    @State private var latestOnly = false
    @State private var showingRemaining = false
    @State private var forgetting: UUID?
    @State private var showingSkips = false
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
                CleanupGoalStatus(workspace: workspace)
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
                if !history.remaining.isEmpty {
                    remainingPanel(history.remaining)
                }
                if !workspace.cleanupRetries.isEmpty {
                    TimelineView(.periodic(from: .now, by: 60)) { _ in
                        let groups = workspace.cleanupRetries
                        if !groups.isEmpty { retrySkippedItems(groups) }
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
            }.confirmationDialog("Clear all activity history?", isPresented: $clearing, titleVisibility: .visible) {
                Button("Clear History", role: .destructive) { workspace.clearHistory() }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("This removes saved paths, remaining selections, skipped items and Put Back options from TidyBeacon. Items in Trash stay there. Use Finder to check them.")
            }
        } else { ProgressView("Loading activity…") }
    }

    private func remainingPanel(_ batches: [BulkCleanup]) -> some View {
        HStack {
            Label("\(batches.reduce(0) { $0 + $1.remaining }) untouched items", systemImage: "pause.circle")
            Spacer()
            Button("Review Remaining…") { showingRemaining = true }
                .disabled(workspace.locked)
        }
        .sheet(isPresented: $showingRemaining) {
            VStack(alignment: .leading, spacing: 12) {
                Text("Review Remaining").font(.title2.bold())
                Text("Only untouched items can return here. Recheck up to 100 at a time and confirm again. Review blocked items separately. Check uncertain moves in Finder.")
                    .fixedSize(horizontal: false, vertical: true)
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 12) {
                        ForEach(batches) { batch in
                            VStack(alignment: .leading, spacing: 8) {
                                HStack {
                                    Text(batch.date, format: .dateTime.month().day().hour().minute()).bold()
                                    Spacer()
                                    Button("Forget Selection…") { forgetting = batch.id }
                                }
                                Text("\(batch.completed) moved · \(batch.blocked) blocked · \(batch.uncertain) uncertain · \(batch.remaining) untouched")
                                if batch.dismissed > 0 { Text("\(batch.dismissed) forgotten").foregroundStyle(.secondary) }
                                ForEach(batch.groups) { group in
                                    ForEach(Array(group.pages.enumerated()), id: \.offset) { index, page in
                                        remainingPage(page, index: index)
                                    }
                                }
                            }.padding(12).panel(12)
                        }
                    }
                }.frame(maxHeight: 320)
                Text("Saved for up to seven days. No prior approval carries over.").font(.callout).foregroundStyle(.secondary)
                HStack { Spacer(); Button("Done") { showingRemaining = false }.keyboardShortcut(.cancelAction) }
            }
            .padding(24).frame(width: 560)
            .confirmationDialog("Forget the remaining selection?", isPresented: Binding(
                get: { forgetting != nil }, set: { if !$0 { forgetting = nil } }
            ), titleVisibility: .visible, presenting: forgetting) { batch in
                Button("Forget Selection", role: .destructive) {
                    showingRemaining = false
                    workspace.dismissRemaining(batch)
                }
                Button("Cancel", role: .cancel) {}
            } message: { _ in
                Text("Forgetting an app also forgets its optional file selections. Files and existing Trash receipts stay in place.")
            }
        }
    }

    private func remainingPage(_ page: CleanupRetry, index: Int) -> some View {
        DisclosureGroup {
            ForEach(page.items) { item in
                HStack {
                    Text(shortPath(item.url)).lineLimit(1).truncationMode(.middle).help(item.url.path)
                    Spacer()
                    Button("Forget…") { forgetting = item.id }
                }.font(.callout)
            }
        } label: {
            HStack {
                Text("\(page.title) · Group \(index + 1)")
                Spacer()
                Button("Review \(page.count)…") {
                    showingRemaining = false
                    workspace.reviewSkippedItems(page, remaining: true)
                }
            }
        }
    }

    private func retrySkippedItems(_ groups: [CleanupRetry]) -> some View {
        let count = groups.reduce(0) { $0 + $1.count }
        return HStack(spacing: 12) {
            Label("\(count.formatted()) skipped \(count == 1 ? "item" : "items") available for review.",
                  systemImage: "clock.arrow.circlepath")
                .font(.callout).fixedSize(horizontal: false, vertical: true)
            Spacer()
            Button("Retry Skipped Items…") { showingSkips = true }
                .popover(isPresented: $showingSkips) {
                    VStack(alignment: .leading, spacing: 10) {
                        Text("Skipped items").font(.title2.bold())
                        Text("Review one item to check for a blocking app. Only individual retries can request a quit. Groups leave busy items in place. Confirm again before anything moves. Dismiss removes the reminder only. Up to 500 skips are kept for seven days.")
                        if let advice = FileUseChecks.highLoadAdvice {
                            Label(advice, systemImage: "clock").foregroundStyle(.orange)
                        }
                        ScrollView {
                            LazyVStack(alignment: .leading, spacing: 12) {
                                ForEach(groups) { group in
                                    Divider()
                                    HStack {
                                        VStack(alignment: .leading) {
                                            Text(verbatim: group.title).font(.headline)
                                            Text("Expires \(group.expires.formatted())").foregroundStyle(.secondary)
                                        }
                                        Spacer()
                                        if group.count > 1 { retryActions(group, label: "Review \(group.count)…") }
                                    }
                                    if let destination = destination(for: group) {
                                        HStack {
                                            if group.canRescanPaths {
                                                Button("Rescan Paths…") {
                                                    showingSkips = false
                                                    workspace.rescanSkippedItems(group)
                                                }
                                                .help("Check only these paths again and start with nothing selected.")
                                            }
                                            Button("Open \(destination.rawValue)") {
                                                showingSkips = false
                                                workspace.page = destination
                                            }
                                        }
                                    }
                                    ForEach(group.items) { item in
                                        HStack(spacing: 12) {
                                            VStack(alignment: .leading, spacing: 4) {
                                                Text(verbatim: item.url.path).lineLimit(1).truncationMode(.middle)
                                                    .help(item.url.path)
                                                if let name = workspace.blockingApps[item.id] {
                                                    Text("Open during the last check by \(name)").fontWeight(.medium)
                                                }
                                                Text(item.reason?.localizedDescription ?? "Review required").foregroundStyle(.secondary)
                                                    .fixedSize(horizontal: false, vertical: true)
                                            }
                                            Spacer()
                                            if let single = group.selecting(item.id) { retryActions(single, label: "Review…") }
                                        }
                                    }
                                }
                            }
                        }
                    }.font(.callout).frame(width: 530, height: 380).padding(18)
                }
        }.disabled(workspace.locked)
    }

    private func destination(for group: CleanupRetry) -> Page? {
        switch group.tool {
        case .browser: .browser
        case .xcode: .developer
        case .advanced: .advanced
        case .ai: .ai
        case .mail: .mail
        case .leftovers: .leftovers
        case nil: group.fileScope?.page
        }
    }

    private func retryActions(_ selection: CleanupRetry, label: String) -> some View {
        HStack {
            Button(label) {
                showingSkips = false
                workspace.reviewSkippedItems(selection)
            }
            Button("Dismiss") {
                showingSkips = false
                workspace.dismissSkippedItems(selection)
            }
        }.fixedSize()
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
