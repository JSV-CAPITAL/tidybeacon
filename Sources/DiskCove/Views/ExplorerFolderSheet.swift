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
            Inspection(title: "Checking eligible files…", load: { [inventory, folder, draft, scanner = workspace.scanner]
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
    private enum Operation { case more, restart, save, add, checkDraft }
    private struct Filter: Equatable {
        let query: FileQuery
        let reviewID: UUID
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
    @State private var result: (filter: Filter, groups: [Downloads.Category: FileQuery.Batch])?
    @State private var page = 0
    @State private var chosen = ExplorerSelection()
    @State private var preview: URL?
    @State private var failure: String?
    @State private var confirmHidden = false
    @State private var coverage = false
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
        if start.2 { _notice = State(initialValue: "The folder or rules changed. Discovery restarted from the beginning.") }
    }

    var body: some View {
        let report = review.report
        let filter = Filter(query: query, reviewID: review.id)
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Batch \(review.batch) · \(report.files.count.formatted()) eligible · \(bytes(review.bytes))")
                Spacer()
                Button("\(review.excludedCount) excluded · \(review.ignoredCount) ignored · \(review.skippedCount) skipped") {
                    coverage.toggle()
                }.popover(isPresented: $coverage) { details }
                Button("Save Draft…") { operation = .checkDraft }
            }.font(.callout).monospacedDigit()
            HStack {
                Text("\(review.examined.formatted()) checked or ignored · \(review.eligible.formatted()) eligible · \(bytes(review.totalBytes)) across all batches")
                Spacer()
                if review.limited {
                    Button("Continue Scanning") { operation = .more }
                        .help("Keep marked files and filters. Replace this list with the next batch.")
                } else {
                    Text(review.skippedCount > 0 ? "Finished with gaps" : "Scan complete")
                }
            }.font(.callout).foregroundStyle(.secondary)
            if let notice { Text(notice).font(.callout).foregroundStyle(.secondary) }
            filters
            if let result, result.filter == filter {
                files(result.groups[category])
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
        .task(id: filter) {
            let groups = await filter.query.grouped(in: report)
            guard !Task.isCancelled, filter.reviewID == review.id, filter.query == query else { return }
            page = 0
            result = (filter, groups)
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
            Text("Save this batch position, filters, search and \(chosen.count) marked paths and identities on this Mac. No file contents or removal approvals are saved." +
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
            case .more:
                let next = try await review.continuing(using: scanner)
                guard !Task.isCancelled, task == operation else { return }
                result = nil
                review = next
            case .restart:
                let next = try await review.restarting(using: scanner)
                let checked = try await chosen.recheck(using: scanner)
                guard !Task.isCancelled, task == operation else { return }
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
                try await scanner.saveExplorerDraft(review, marks: chosen, query: query, category: category, replacing: existing)
                saved()
                notice = "Draft saved. Resume or forget it in Space Explorer."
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
            canRestart = task == .more
            failure = task == .save || task == .checkDraft
                ? "The draft changed or couldn’t be saved. Check access and the saved review in Explorer."
                : error.localizedDescription
        }
    }

    private var details: some View {
        let report = review.report
        return VStack(alignment: .leading, spacing: 8) {
            Text("Coverage across all batches").font(.headline)
            Text("\(review.excludedCount) protected or unsupported · Includes links, ineligible types and excluded folders.")
            Text("\(review.ignoredCount) ignored · Items on your Ignore List.")
            Text("\(review.deniedCount) denied · macOS refused access.")
            Text("\(review.skippedCount - review.deniedCount) other failures · Couldn’t read a file or folder.")
            Text("Hidden entries and contents of excluded folders aren’t counted.").foregroundStyle(.secondary)
            if !report.issues.isEmpty {
                Text("Examples in this batch").fontWeight(.medium)
                ScrollView { Text(report.issues.joined(separator: "\n")).textSelection(.enabled) }.frame(maxHeight: 140)
            }
        }.padding(16).frame(width: 380)
    }

    private var filters: some View {
        HStack {
            Picker("Type", selection: $category) {
                ForEach([Downloads.Category.all, .documents, .images, .media], id: \.self) { Text($0.rawValue) }
            }.onChange(of: category) { page = 0 }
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
            TextField("Search paths", text: $query.search).textFieldStyle(.roundedBorder)
        }.labelsHidden()
    }

    private func files(_ batch: FileQuery.Batch?) -> some View {
        let matches = batch?.files ?? []
        let size = BulkCleanup.batchLimit
        let last = max(0, matches.count - 1) / size
        let index = min(page, last)
        let rows = matches.dropFirst(index * size).prefix(size)
        let visible = Set(rows.map(\.url)).filter { !prior.contains($0) }
        let hidden = chosen.urls.subtracting(visible).count
        let overLimit = prior.count + chosen.count > max(1, workspace.remainingCapacity)
        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("\(matches.count.formatted()) matches · \(bytes(batch?.total ?? 0))")
                Spacer()
                Button("Select Page") {
                    for file in rows where !prior.contains(file.url) { review.mark(file, in: &chosen) }
                }.disabled(visible.isSubset(of: chosen.urls) || chosen.urls.union(visible).count > BulkCleanup.capacity)
                Button("Previous") { page = index - 1 }.disabled(index == 0)
                Text("\(index + 1) of \(last + 1)").monospacedDigit()
                Button("Next") { page = index + 1 }.disabled(index == last)
            }
            if rows.isEmpty {
                ContentUnavailableView("No matching files", systemImage: "doc.text.magnifyingglass")
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(rows) { file in
                            row(file)
                            Divider()
                        }
                    }.padding(.horizontal, 12)
                }.panel().id(index)
            }
            Text(overLimit ? "Choose fewer files or finish a saved selection in Activity. Up to \(workspace.remainingCapacity) saved items available."
                 : "\(prior.count) already selected in Explorer · \(chosen.count) new · \(hidden) outside this page")
                .font(.callout).foregroundStyle(overLimit ? Color.orange : Color.secondary)
            HStack {
                Text("Review all selected paths in Explorer before moving files.").font(.callout)
                Spacer()
                Button("Clear New") { chosen = ExplorerSelection() }.disabled(chosen.count == 0)
                Button("Add \(chosen.count) to Selection") {
                    if hidden > 0 { confirmHidden = true } else { operation = .add }
                }.disabled(chosen.count == 0 || overLimit).buttonStyle(.borderedProminent)
            }
        }
        .alert("Include \(hidden) choices outside this page?", isPresented: $confirmHidden) {
            Button("Add All \(chosen.count)") { operation = .add }
            Button("Keep Current Page Only") { for url in chosen.urls.subtracting(visible) { chosen.remove(url) } }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This adds files to your Explorer selection for review. Nothing moves yet.")
        }
    }

    private func row(_ file: FileItem) -> some View {
        let saved = prior.contains(file.url)
        return HStack(spacing: 10) {
            Toggle(isOn: Binding(get: { saved || chosen.contains(file.url) }, set: { enabled in
                if enabled {
                    if !review.mark(file, in: &chosen) { failure = "Choose fewer files before marking another." }
                } else { chosen.remove(file.url) }
            })) {
                VStack(alignment: .leading) {
                    Text(file.url.lastPathComponent).fontWeight(.medium)
                    Text(shortPath(file.url.deletingLastPathComponent())).foregroundStyle(.secondary)
                }.lineLimit(1).truncationMode(.middle).help(file.url.path)
            }.toggleStyle(.checkbox).disabled(saved)
            Spacer()
            Text(file.modified, style: .date).foregroundStyle(.secondary)
            Text(bytes(file.allocated)).monospacedDigit()
            Button {
                if file.isCurrent() { preview = file.url }
                else { failure = "File changed or unavailable. Reopen the folder review." }
            } label: { Image(systemName: "eye") }.buttonStyle(.borderless)
                .accessibilityLabel("Preview \(file.url.lastPathComponent)")
            RevealButton(url: file.url)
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
