import SwiftUI
import CoveCore

/// Recent operations and saved review reminders have different retention periods.
/// Keep their counts separate, even when several batches include the same path.
struct CleanupRecoveryReview: View {
    enum Tab: Identifiable, Hashable {
        case completed, blocked, untouched
        var id: Self { self }
    }

    let workspace: Workspace
    let history: ActivityHistory
    @State var tab: Tab
    @Environment(\.dismiss) private var dismiss
    @State private var forgetting: UUID?
    @State private var checking: Task<Void, Never>?
    @State private var checks: FileUseChecks?
    @State private var status: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Cleanup Review").font(.title2.bold())
            if let move = history.interrupted?.review, move.outcome == .uncertain {
                Label("Uncertain move · Check \(shortPath(URL(filePath: move.path))) and Trash in Finder.",
                      systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.orange).lineLimit(2).truncationMode(.middle).help(move.path)
            }
            TimelineView(.periodic(from: .now, by: 60)) { _ in
                let groups = history.cleanupRetries
                let batches = history.remaining
                let completed = history.records.filter { ($0.kind == .trash || $0.kind == .restore) && !$0.failed }
                Picker("Cleanup Review", selection: $tab) {
                    Text("Completed (\(completed.count))").tag(Tab.completed)
                    Text("Blocked (\(groups.reduce(0) { $0 + $1.count }))").tag(Tab.blocked)
                    Text("Untouched (\(batches.reduce(0) { $0 + $1.remaining }))").tag(Tab.untouched)
                }.pickerStyle(.segmented).labelsHidden()
                if tab != .completed {
                    FileUseAdvisory()
                    Text("Saved selections across cleanups · Up to seven days. Check Readiness only inspects one item. Review and confirm separately before anything moves.")
                        .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                if tab == .untouched { QueueControls(workspace: workspace) }
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 12) {
                        switch tab {
                        case .completed:
                            Text("Recorded moves and restores over the last 30 days. Use Recovery Center for current restore options.")
                            ForEach(completed) { record in
                                HStack {
                                    Text(verbatim: record.detail ?? record.title)
                                        .lineLimit(1).truncationMode(.middle).help(record.detail ?? record.title)
                                    Spacer()
                                    Text(record.kind == .restore ? "Put back" : "Moved to Trash")
                                    Text(record.date, format: .dateTime.month().day().hour().minute())
                                }.font(.callout)
                            }
                            if completed.isEmpty { Text("No moves or restores recorded.") }
                        case .blocked:
                            blocked(groups)
                        case .untouched:
                            untouched(batches)
                        }
                    }
                }.id(tab)
            }.disabled(checking != nil || workspace.locked)
            if let status {
                Text(status).font(.callout).lineLimit(4).truncationMode(.middle)
                    .accessibilityAddTraits(.updatesFrequently)
            }
            HStack {
                if let checking {
                    ProgressView().controlSize(.small)
                    if let probe = checks?.activeProbe {
                        TimelineView(.periodic(from: .now, by: 1)) { _ in
                            Text("Checking file use · \(probe.elapsedSeconds) s").monospacedDigit()
                        }
                    }
                    Button(checking.isCancelled ? "Stopping…" : "Stop Checking") {
                        status = "Stopping the readiness check…"
                        checking.cancel()
                    }.disabled(checking.isCancelled)
                }
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction).disabled(checking != nil)
            }
        }
        .onChange(of: tab) { status = nil }
        .onDisappear { checking?.cancel() }
        .interactiveDismissDisabled(checking != nil)
        .padding(22).frame(width: 656, height: 500)
        .confirmationDialog("Forget the remaining selection?", isPresented: Binding(
            get: { forgetting != nil }, set: { if !$0 { forgetting = nil } }
        ), titleVisibility: .visible, presenting: forgetting) { batch in
            Button("Forget Selection", role: .destructive) {
                dismiss()
                workspace.dismissRemaining(batch)
            }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text("Forgetting an app also forgets its optional file selections. Files and existing Trash receipts stay in place.")
        }
    }

    private func readiness(_ item: CleanupRetry.Item) -> some View {
        Button("Check Readiness") {
            guard checking == nil, !workspace.locked else { return }
            guard let history = workspace.history, history.hasReminder(item.id) else {
                status = "This review changed or expired. Nothing moved."
                return
            }
            let rules = workspace.ignored
            let folders = workspace.maintenance.folders
            guard rules == IgnoreList(defaults: .standard) else {
                status = "The Ignore List changed. Review the current rules and scan again."
                return
            }
            let leaf = item.url.lastPathComponent
            let name = leaf.rangeOfCharacter(from: .controlCharacters.union(.newlines)) == nil
                ? String(leaf.prefix(64)) : "Selected item"
            let checks = FileUseChecks()
            self.checks = checks
            status = "Checking \(name)…"
            let worker = Task.detached(priority: .userInitiated) { [history, applications = workspace.applications] in
                try FileUseChecks.$current.withValue(checks) {
                    try history.checkReadiness(of: item.id, ignoring: rules, applications: applications,
                                               isRunning: appIsRunning, isKnown: appIsKnown,
                                               xcodeIsBusy: xcodeIsBusy, smartFolders: folders)
                }
            }
            checking = Task {
                let result = await withTaskCancellationHandler {
                    await worker.result
                } onCancel: { worker.cancel() }
                defer { self.checks = nil; checking = nil }
                guard !Task.isCancelled else { status = "Check stopped. Nothing moved."; return }
                guard !workspace.locked, rules == IgnoreList(defaults: .standard), folders == workspace.maintenance.folders,
                      workspace.history?.hasReminder(item.id) == true
                else { status = "This review changed or expired. Nothing moved."; return }
                switch result {
                case .success(true): status = "\(name) · Ready for review at \(Date.now.formatted(date: .omitted, time: .standard)). File use will be checked again."
                case .success(false): status = "\(name) · Couldn’t confirm eligibility. Check for changes, a running app or a required app removal."
                case .failure(let error): status = "\(name) · \((error as? FileUseFailure)?.localizedDescription ?? "Couldn’t verify this item. Scan again.")"
                }
            }
        }.help("Inspect the saved item without quitting an app or moving anything.")
    }

    @ViewBuilder private func untouched(_ batches: [BulkCleanup]) -> some View {
        Text("Sort within each group. Application matches include the whole group in its original order. Check uncertain moves in Finder.")
        if batches.isEmpty { Text("No untouched items saved.") }
        ForEach(batches) { batch in
            VStack(alignment: .leading, spacing: 8) {
                let groups = batch.groups.compactMap { $0.matching(workspace.queueFilter) }
                let shown = groups.reduce(0) { $0 + $1.count }
                let estimate = batch.estimate
                HStack {
                    Text(batch.date, format: .dateTime.month().day().hour().minute()).bold()
                    Spacer()
                    Button("Forget Selection…") { forgetting = batch.id }.disabled(shown != batch.remaining)
                }
                Text("\(batch.completed) moved · \(batch.blocked) blocked · \(batch.uncertain) uncertain · \(batch.remaining) untouched")
                ProgressView(value: Double(batch.planned - batch.remaining), total: Double(batch.planned))
                    .accessibilityLabel("Addressed including skipped items")
                Text("All pending · \(bytes(estimate.bytes)) estimated · \(estimate.unknown) sizes unknown · \(batch.remaining - shown) hidden")
                    .font(.callout).foregroundStyle(.secondary)
                if let next = groups.first?.pages.first {
                    Button("Review Next Batch (\(next.count))…") { review(next) }.buttonStyle(.borderedProminent)
                } else { Text("No matches in this selection.") }
                if batch.dismissed > 0 { Text("\(batch.dismissed) forgotten").foregroundStyle(.secondary) }
                ForEach(groups) { group in
                    ForEach(Array(group.pages.enumerated()), id: \.offset) { index, page in
                        remainingPage(page, index: index)
                    }
                }
            }.padding(12).panel(12)
        }
    }

    private func review(_ group: CleanupRetry) {
        dismiss()
        workspace.reviewSkippedItems(group, remaining: true)
    }

    private func remainingPage(_ page: CleanupRetry, index: Int) -> some View {
        DisclosureGroup {
            ForEach(page.items) { item in
                HStack {
                    Text(shortPath(item.url)).lineLimit(1).truncationMode(.middle).help(item.url.path)
                    Spacer()
                    readiness(item)
                    Button("Forget…") { forgetting = item.id }
                }.font(.callout)
            }
        } label: {
            HStack {
                Text("\(page.title) · Group \(index + 1)")
                Spacer()
                Button("Review \(page.count)…") {
                    review(page)
                }
            }
        }
    }

    @ViewBuilder private func blocked(_ groups: [CleanupRetry]) -> some View {
        Text("Only skipped items with a saved retry are listed. Check Failed in Activity for other attempts. Only individual reviews can request a normal quit.")
        if groups.isEmpty { Text("No blocked items available for retry.") }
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
                            dismiss()
                            workspace.rescanSkippedItems(group)
                        }
                        .help("Check only these paths again and start with nothing selected.")
                    }
                    Button("Open \(destination.rawValue)") {
                        dismiss()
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
                    readiness(item)
                    if let single = group.selecting(item.id) { retryActions(single, label: "Review…") }
                }
            }
        }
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
                dismiss()
                workspace.reviewSkippedItems(selection)
            }
            Button("Dismiss") {
                dismiss()
                workspace.dismissSkippedItems(selection)
            }
        }.fixedSize()
    }
}


private struct QueueControls: View {
    @Bindable var workspace: Workspace

    var body: some View {
        HStack {
            TextField("Name, path or group", text: $workspace.queueFilter.search)
                .textFieldStyle(.roundedBorder)
            Picker("Source", selection: $workspace.queueFilter.source) {
                ForEach(CleanupRetry.QueueFilter.Source.allCases, id: \.self) { Text($0.rawValue) }
            }.labelsHidden().frame(width: 132)
            Picker("Sort", selection: $workspace.queueFilter.order) {
                ForEach(CleanupRetry.QueueFilter.Order.allCases, id: \.self) { Text($0.rawValue) }
            }.labelsHidden().frame(width: 135)
            Button("Reset") { workspace.queueFilter = .init() }
        }
    }
}
