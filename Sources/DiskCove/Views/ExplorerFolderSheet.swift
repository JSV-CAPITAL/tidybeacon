import SwiftUI
import QuickLook
import CoveCore

struct ExplorerFolderSheet: View {
    let workspace: Workspace
    let inventory: SpaceInventory?
    let folder: URL
    var draft: ExplorerDraft? = nil
    var saved: () -> Void = {}
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Review folder").font(.title2.bold())
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            Text(shortPath(folder)).lineLimit(1).truncationMode(.middle).help(folder.path)
            Text("Includes eligible documents and media in subfolders. Hidden items, protected locations, archives and installers stay out. Folders never move.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Inspection(title: draft == nil ? "Checking eligible files…" : "Rebuilding the saved review…", load: { [inventory, folder, draft, scanner = workspace.scanner]
                () throws -> (ExplorerFolderReview, ExplorerSelection.Review?, Bool) in
                if let draft { return try draft.resume(using: scanner) }
                guard let inventory else { throw CocoaError(.fileReadUnknown) }
                return (try inventory.reviewFolder(folder), nil, false)
            }) { start in
                FolderFiles(workspace: workspace, start: start, draft: draft, saved: saved)
            }
        }
        .padding(22).frame(width: 780, height: 620)
    }
}

private struct FolderFiles: View {
    private enum Operation: Equatable { case more, restart, save, queue, add, checkDraft, bulk(ExplorerFolderReview.MarkAction) }
    private struct Filter: Equatable {
        let query: FileQuery
        let category: Downloads.Category
        let order: ExplorerFolderReview.Order
        let reviewID: UUID
        let page: Int
        let anchor: URL?
    }

    let workspace: Workspace
    let saved: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var review: ExplorerFolderReview
    @State private var subset: ExplorerSelection.Review?
    @State private var operation: Operation?
    @State private var canRestart = false
    @State private var confirmSave = false
    @State private var existing: ExplorerDraft?
    @State private var notice: String?
    @State private var query: FileQuery
    @State private var category: Downloads.Category
    @State private var order: ExplorerFolderReview.Order
    @State private var result: (filter: Filter, page: ExplorerFolderReview.Page)?
    @State private var page = 0
    @State private var anchor: URL?
    @State private var top: URL?
    @State private var chosen = ExplorerSelection()
    @State private var preview: URL?
    @State private var failure: String?
    @State private var confirmHidden = false
    @State private var coverage = false
    @State private var proposal: ExplorerFolderReview.Proposal?
    @State private var previewMarks = false
    private var prior: ExplorerSelection { workspace.explorerSelection }

    init(workspace: Workspace, start: (ExplorerFolderReview, ExplorerSelection.Review?, Bool),
         draft: ExplorerDraft?, saved: @escaping () -> Void) {
        self.workspace = workspace
        self.saved = saved
        _review = State(initialValue: start.0)
        _subset = State(initialValue: start.1)
        var initial = FileQuery()
        initial.filter = .all
        initial.filter.requireBoth = true
        _query = State(initialValue: draft?.query ?? initial)
        _category = State(initialValue: draft?.category ?? .all)
        _order = State(initialValue: draft?.order ?? .largest)
        if !start.2 {
            _page = State(initialValue: draft?.page ?? 0)
            _anchor = State(initialValue: draft?.anchor)
        }
        if start.2 { _notice = State(initialValue: "The folder or rules changed. Discovery restarted from the beginning.") }
    }

    private var filter: Filter {
        Filter(query: query, category: category, order: order, reviewID: review.id, page: page, anchor: anchor)
    }

    private func navigate(_ target: Int = 0) {
        anchor = nil
        top = nil
        page = target
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Scanned \(review.batch.formatted()) \(review.batch == 1 ? "batch" : "batches") · \(review.examined.formatted()) entries")
                Spacer()
                Button("\(review.excludedCount) excluded · \(review.ignoredCount) ignored · \(review.skippedCount) skipped") {
                    coverage.toggle()
                }.popover(isPresented: $coverage) { details }
                Button("Save Draft…") { operation = .checkDraft }.disabled(result?.filter != filter || chosen.count > BulkCleanup.capacity)
            }.font(.callout).monospacedDigit()
            HStack {
                Text("\(review.eligible.formatted()) eligible · \(bytes(review.totalBytes)) across scanned batches")
                Spacer()
                if review.limited {
                    Text("Partial results")
                    Button("Continue Scanning") { operation = .more }
                        .help("Add the next batch to the search. All existing choices and filters stay in place.")
                } else {
                    Text(review.skippedCount > 0 ? "Finished with gaps" : "Scan complete")
                }
            }.font(.callout).foregroundStyle(.secondary)
            if let notice { Text(notice).font(.callout).foregroundStyle(.secondary) }
            filters
            if let result, result.filter == filter {
                files(result.page)
            } else if failure != nil {
                Spacer()
            } else {
                ProgressView("Filtering files…").frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            if let failure {
                HStack {
                    Text(failure).font(.callout).foregroundStyle(.orange)
                    if canRestart { Button("Restart and Recheck Marks") { operation = .restart } }
                }
            }
        }
        .disabled(operation != nil || workspace.locked)
        .quickLookPreview($preview)
        .task(id: filter) { [filter, review] in
            do {
                if !filter.query.search.isEmpty { try await Task.sleep(for: .milliseconds(150)) }
                let found = try await review.page(query: filter.query, category: filter.category, order: filter.order,
                                                  number: filter.page, anchor: filter.anchor, using: workspace.scanner)
                guard !Task.isCancelled, filter == self.filter else { return }
                top = found.rows.first { $0.id == filter.anchor }?.id
                result = (filter, found)
            } catch {
                guard !Task.isCancelled, filter == self.filter else { return }
                canRestart = true
                failure = error.localizedDescription
            }
        }
        .overlay {
            if let operation {
                VStack {
                    ProgressView(operation == .more ? "Checking next batch…" : "Checking review…")
                    Button("Cancel") { self.operation = nil }
                }.padding().background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
            }
        }
        .sheet(item: $subset) { result in
            ExplorerSubsetSheet(review: result, action: "Mark Eligible Files") { chosen = result.current }
        }
        .alert("Save this review for seven days?", isPresented: $confirmSave) {
            Button(existing == nil ? "Save Draft" : "Replace Draft") { operation = .save }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Save your search, filters, sort, page, first visible path and \(chosen.count) marked paths and identities on this Mac. Resuming scans these batches again. The temporary index, contents and approvals are not saved." +
                 (existing.map { "\nReplaces the saved draft for \(shortPath($0.folder))." } ?? ""))
        }
        .task(id: operation) { await perform() }
    }

    private func perform() async {
        guard let task = operation else { return }
        defer { if !Task.isCancelled { operation = nil } }
        failure = nil
        canRestart = false
        notice = nil
        guard !workspace.locked, workspace.rulesAreCurrent() else { return }
        let scanner = workspace.scanner
        do {
            switch task {
            case .bulk(let action):
                let snapshot = filter
                let change = try await review.propose(action, query: query, category: category, order: order,
                                                      chosen: chosen, prior: prior, capacity: workspace.explorerCapacity + prior.count,
                                                      using: scanner)
                guard !Task.isCancelled, task == operation, snapshot == filter, workspace.rulesAreCurrent() else { return }
                proposal = change
                previewMarks = true
            case .more:
                let next = try await review.continuing(using: scanner)
                guard !Task.isCancelled, task == operation else { return }
                if let result, result.filter == filter {
                    let current = result.page
                    if current.number == 0, top == nil || top == current.rows.first?.id {
                        navigate()
                    } else {
                        anchor = top ?? current.rows.first?.id
                        page = current.number
                    }
                } else {
                    navigate()
                }
                result = nil
                review = next
            case .restart:
                let next = try await review.restarting(using: scanner)
                let checked = try await chosen.recheck(using: scanner)
                guard !Task.isCancelled, task == operation else { return }
                navigate()
                result = nil
                review = next
                if chosen.count > 0 {
                    chosen = ExplorerSelection()
                    subset = checked
                }
                notice = "Restarted from the beginning. Previous totals were cleared."
            case .checkDraft:
                let previous = try await scanner.explorerDraft()
                try Task.checkCancellation()
                existing = previous
                confirmSave = true
            case .save:
                guard let result, result.filter == filter else { throw CocoaError(.fileReadUnknown) }
                try await scanner.saveExplorerDraft(review, marks: chosen, query: query, category: category, order: order,
                    page: result.page.number, anchor: top ?? result.page.rows.first?.id, replacing: existing)
                saved()
                notice = "Draft saved. Resume or forget it in Space Explorer."
            case .queue:
                let checked = try await chosen.recheck(using: scanner)
                guard !Task.isCancelled, task == operation else { return }
                if checked.issues.isEmpty {
                    try await workspace.queueExplorer(checked.current)
                    dismiss()
                    workspace.page = .activity
                } else { subset = checked }
            case .add:
                let checked = try await chosen.recheck(using: scanner)
                guard !Task.isCancelled, task == operation, !workspace.locked, workspace.rulesAreCurrent() else { return }
                if checked.issues.isEmpty {
                    workspace.explorerSelection = try prior.merging(checked.current)
                    dismiss()
                } else { subset = checked }
            }
        } catch {
            guard !Task.isCancelled else { return }
            if task == .queue {
                failure = "Couldn’t save this queue. Check for overlapping choices in Activity, changed files or insufficient space. Try fewer files. Nothing moved."
                return
            }
            canRestart = task == .more
            failure = task == .save || task == .checkDraft
                ? "The draft changed or couldn’t be saved. Check access and the saved review in Explorer."
                : error.localizedDescription
        }
    }

    private var details: some View {
        return VStack(alignment: .leading, spacing: 8) {
            Text("Coverage across all batches").font(.headline)
            Text("\(review.excludedCount) protected or unsupported · Includes links, ineligible types and excluded folders.")
            Text("\(review.ignoredCount) ignored · Items on your Ignore List.")
            Text("\(review.deniedCount) denied · macOS refused access.")
            Text("\(review.skippedCount - review.deniedCount) other failures · Couldn’t read a file or folder.")
            Text("Hidden entries count as excluded. Contents of excluded folders are not counted. Sizes reflect the scan. Changed matches are unavailable for marking.").foregroundStyle(.secondary)
            if !review.issues.isEmpty {
                Text("Examples across scanned batches").fontWeight(.medium)
                ScrollView { Text(review.issues.joined(separator: "\n")).textSelection(.enabled) }.frame(maxHeight: 140)
            }
        }.padding(16).frame(width: 380)
    }

    private var filters: some View {
        HStack {
            Picker("Type", selection: $category) {
                ForEach([Downloads.Category.all, .documents, .images, .media], id: \.self) { Text($0.rawValue) }
            }
            Picker("Size", selection: $query.filter.minimumBytes) {
                Text("Any size").tag(Int64(0))
                Text("≥ 10 MB").tag(Int64(10_000_000))
                Text("≥ 100 MB").tag(Int64(100_000_000))
                Text("≥ 1 GB").tag(Int64(1_000_000_000))
            }
            Picker("Modified", selection: $query.filter.minimumDays) {
                Text("Any age").tag(0)
                Text("≥ 30 days").tag(30)
                Text("≥ 90 days").tag(90)
                Text("≥ 1 year").tag(365)
            }
            Picker("Sort", selection: $order) {
                ForEach(ExplorerFolderReview.Order.allCases, id: \.self) { Text($0.rawValue) }
            }
            TextField("Search all scanned paths", text: $query.search).textFieldStyle(.roundedBorder).frame(minWidth: 160)
        }.labelsHidden()
        .onChange(of: query) { navigate() }
        .onChange(of: category) { navigate() }
        .onChange(of: order) { navigate() }
    }

    private func files(_ matches: ExplorerFolderReview.Page) -> some View {
        let rows = matches.rows
        let visible = Set(rows.compactMap { $0.file?.url }).filter { !prior.contains($0) }
        let hidden = chosen.urls.subtracting(visible).count
        let queue = prior.count + chosen.count > max(1, workspace.remainingCapacity) && chosen.count > 1
        let overLimit = queue ? chosen.count > workspace.explorerCapacity : prior.count + chosen.count > max(1, workspace.remainingCapacity)
        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("\(matches.count.formatted()) matches · \(bytes(matches.total))")
                Spacer()
                Menu("Matching") {
                    ForEach(ExplorerFolderReview.MarkAction.allCases, id: \.self) { action in
                        Button(action.rawValue + "…") { operation = .bulk(action) }
                    }
                }.fixedSize().disabled(matches.count == 0)
                Button("Select Page") {
                    for file in rows where visible.contains(file.id) { file.mark(in: &chosen) }
                }.disabled(visible.isSubset(of: chosen.urls) || chosen.urls.union(visible).count > BulkCleanup.explorerCapacity)
                Button("Previous") { navigate(matches.number - 1) }.disabled(matches.number == 0)
                Text("\(matches.number + 1) of \(matches.last + 1)").monospacedDigit()
                Button("Next") { navigate(matches.number + 1) }.disabled(matches.number == matches.last)
            }
            if rows.isEmpty {
                ContentUnavailableView("No matching files", systemImage: "doc.text.magnifyingglass")
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(rows) { item in row(item).overlay(alignment: .bottom) { Divider() } }
                    }.scrollTargetLayout().padding(.horizontal, 12)
                }.scrollPosition(id: $top, anchor: .top).panel().id(matches.number)
            }
            Text(overLimit ? "Choose fewer files or finish a saved selection in Activity. Up to \(workspace.explorerCapacity) queue slots available."
                 : "\(prior.count) already in Explorer · \(chosen.count) new (\(bytes(chosen.bytes))) · \(hidden) hidden or unavailable")
                .font(.callout).foregroundStyle(overLimit ? Color.orange : Color.secondary)
            HStack {
                Text(queue ? "Queue new marks only. Review each batch in Activity." : "Review all selected paths in Explorer before moving files.").font(.callout)
                Spacer()
                Button("Clear New") { chosen = ExplorerSelection() }.disabled(chosen.count == 0)
                Button(queue ? "Queue \(chosen.count)…" : "Add \(chosen.count) to Selection") {
                    if queue || hidden > 0 { confirmHidden = true } else { operation = .add }
                }.disabled(chosen.count == 0 || overLimit).buttonStyle(.borderedProminent)
            }
        }
        .alert("Preview matching files", isPresented: $previewMarks, presenting: proposal) { change in
            Button("Apply Marks") { chosen = change.selection }
            Button("Cancel", role: .cancel) {}
        } message: { change in
            let hiddenMarks = change.selection.urls.subtracting(visible).count
            let deferred = change.deferred > 0 ? "\n\(change.deferred) beyond capacity remain unmarked. Finish pending batches, then rescan and review the rest." : ""
            let coverage = review.limited ? "Partial scan" : "Scanned results"
            Text("\(coverage) · \(matches.count) matches. Add \(change.added), remove \(change.removed).\n\(change.selection.count) marks · \(bytes(change.selection.bytes)), including \(hiddenMarks) off this page and \(change.outsideFilter) outside this filter.\n\(review.excludedCount) excluded · \(review.ignoredCount) ignored · \(review.skippedCount) skipped · \(change.unavailable) unavailable. \(prior.count) prior Explorer marks stay unchanged.\(deferred)\nNothing moves. Review and confirm each batch of up to 100 separately.")
        }
        .alert("Recheck \(hidden) hidden or unavailable choices?", isPresented: $confirmHidden) {
            Button(queue ? "Save Queue" : "Add All \(chosen.count)") { operation = queue ? .queue : .add }
            Button("Keep Current Page Only") { for url in chosen.urls.subtracting(visible) { chosen.remove(url) } }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(queue ? "Save \(chosen.count) new paths and file identities locally for up to seven days, including \(hidden) hidden choices. Existing Explorer marks stay separate. In Activity → Review Remaining, recheck and confirm each group of up to 100. Nothing moves now." : "This adds files to your Explorer selection for review. Nothing moves yet.")
        }
    }

    private func row(_ item: ExplorerFolderReview.Page.Row) -> some View {
        let saved = prior.contains(item.id)
        return HStack(spacing: 10) {
            Toggle(isOn: Binding(get: { saved || chosen.contains(item.id) }, set: { enabled in
                if enabled {
                    if !item.mark(in: &chosen) { failure = "Choose fewer files before marking another." }
                } else { chosen.remove(item.id) }
            })) {
                VStack(alignment: .leading) {
                    Text(item.id.lastPathComponent).fontWeight(.medium)
                    Text(shortPath(item.id.deletingLastPathComponent())).foregroundStyle(.secondary)
                }.lineLimit(1).truncationMode(.middle).help(item.id.path)
            }.toggleStyle(.checkbox).disabled(saved || (item.file == nil && !chosen.contains(item.id)))
            Spacer()
            if let file = item.file {
                Text(file.modified, style: .date).foregroundStyle(.secondary)
                Text(bytes(file.allocated)).monospacedDigit()
                Button {
                    if workspace.rulesAreCurrent(), let url = item.preview(using: workspace.scanner) { preview = url }
                    else { failure = "File changed or unavailable. Reopen the folder review." }
                } label: { Image(systemName: "eye") }.buttonStyle(.borderless)
                    .accessibilityLabel("Preview \(file.url.lastPathComponent)")
                RevealButton(url: file.url)
            } else {
                Text("Changed or unavailable · Rescan").foregroundStyle(.orange)
            }
        }.frame(height: 50)
    }
}

struct ExplorerSubsetSheet: View {
    let review: ExplorerSelection.Review
    let action: String
    let accept: () -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Review checked files").font(.title2.bold())
            Text("Check every path, including choices outside the current page or filters. Nothing moves until you review and confirm in Explorer.")
                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 10) {
                    if !review.issues.isEmpty {
                        Text("\(review.issues.count) left out").font(.headline)
                        ForEach(review.issues) { issue in
                            Text("\(issue.reason) · \(shortPath(issue.id))").foregroundStyle(.orange)
                        }
                    }
                    Text("\(review.current.count) eligible · \(bytes(review.current.bytes))").font(.headline)
                    ForEach(review.current.selected) { file in
                        Text(shortPath(file.url))
                    }
                }.textSelection(.enabled)
            }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button(action) { accept(); dismiss() }.buttonStyle(.borderedProminent).disabled(review.current.count == 0)
            }
        }.padding(22).frame(width: 620, height: 440)
    }
}
