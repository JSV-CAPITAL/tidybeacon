import SwiftUI
import CoveCore

@MainActor @Observable
final class CareFileSession: Identifiable {
    let id = UUID()
    @ObservationIgnored private(set) var sections: [SmartCleanup.Section]
    let options: CareOptions
    private(set) var date: Date?
    private(set) var selection: Workspace.PreviewSelection
    private(set) var position: CareDraft.Position
    private(set) var notice: String?
    var filter: CareReviewIndex.Filter
    private(set) var matches = [CareReviewIndex.Row]()
    private(set) var hiddenCount = 0
    var page = 0
    var top: URL?
    private var applied: CareReviewIndex.Filter?
    @ObservationIgnored private var index: CareReviewIndex?
    @ObservationIgnored private var indexed = 0
    @ObservationIgnored private var restoring = true
    var ready: Bool { applied == filter }
    var size: Int { SmartCleanup.Section.pageSize }
    var pages: Int { max(1, (matches.count + size - 1) / size) }
    var visible: ArraySlice<CareReviewIndex.Row> { matches.dropFirst(page * size).prefix(size) }

    init(sections: [SmartCleanup.Section], options: CareOptions, picks: [URL: Int64], date: Date?,
         position: CareDraft.Position = .init()) {
        self.sections = sections
        self.options = options
        self.date = date
        self.selection = .init(picks)
        self.position = position
        filter = .init(category: position.category, search: position.search,
                       order: .init(rawValue: position.sort) ?? .original)
    }

    func append(_ section: SmartCleanup.Section) {
        guard date == nil else { return }
        sections.append(section)
    }

    var currentPosition: CareDraft.Position {
        .init(category: filter.category, search: filter.search, sort: filter.order.rawValue,
              page: page, anchor: top ?? visible.first?.id)
    }

    func finish(_ report: CareReport, retained: [URL: Int64]) {
        let kept = selection.picks.filter { retained[$0.key] == $0.value }
        let dropped = selection.count - kept.count
        notice = dropped == 0 ? "Scan complete. Marks rechecked. Review your choices before confirming."
            : "Scan complete. Cleared \(dropped) changed or ineligible marks. Review the remaining choices."
        position = currentPosition
        selection = .init(kept)
        date = report.date
        sections = report.cleanup.sections
        matches = []
        applied = nil
        index = nil
        indexed = 0
        restoring = true
    }

    /// Keep the last displayed page interactive while newly discovered rows are indexed off the main actor.
    func refresh(_ request: CareReviewIndex.Filter, rules: IgnoreList) async throws {
        let start = date
        let end = sections.count
        guard !ready || end > indexed else { return }
        var next: CareReviewIndex
        if var existing = index {
            if end > indexed { try await existing.append(sections[indexed..<end]) }
            next = existing
        } else {
            next = try await CareReviewIndex(sections: sections, ignoring: rules)
        }
        try Task.checkCancellation()
        guard start == date, request == filter else { return }
        let anchor = restoring ? position.anchor : ready ? currentPosition.anchor : nil
        let result = try await next.review(request, picks: selection.picks, anchor: anchor)
        try Task.checkCancellation()
        guard start == date, request == filter else { return }
        // Don't jump back to an outdated anchor if the user scrolled during sorting.
        if ready && anchor != currentPosition.anchor { return }
        let previousPage = restoring ? position.page : ready ? page : 0
        index = next
        indexed = end
        matches = result.rows
        hiddenCount = result.hidden
        page = min(pages - 1, result.offset.map { $0 / size } ?? previousPage)
        top = result.offset == nil ? nil : anchor
        restoring = false
        applied = request
    }
}

private extension CareReviewIndex.Order {
    var title: String {
        switch self {
        case .original: "Scan order"
        case .size: "Largest first"
        case .name: "Filename"
        case .age: "Oldest modified"
        }
    }
}

struct CareFileReview: View {
    let workspace: Workspace
    @Bindable var review: CareFileSession
    private struct Request: Equatable {
        let filter: CareReviewIndex.Filter
        let date: Date?
        let paused: Bool
    }

    @State private var issue: String?
    @State private var confirmHidden = false
    @State private var protection = false
    @State private var saving = false
    @State private var confirmingSave = false
    @State private var previous: CareDraft?
    @State private var savedUntil: Date?
    @Environment(\.dismiss) private var dismiss

    private var selection: Workspace.PreviewSelection { review.selection }
    private var ready: Bool {
        review.ready && !workspace.recheckingPreview && !workspace.stoppingSmartScan
    }
    private var categories: [SmartCleanup.Category] {
        var seen = Set<SmartCleanup.Category>()
        var result = review.sections.map(\.id).filter { seen.insert($0).inserted }
        if let saved = review.filter.category, !seen.contains(saved) { result.append(saved) }
        return result
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Review cleanup files").font(.title2.bold())
                Spacer()
                Button("Protected items") { protection = true }.popover(isPresented: $protection) {
                    protectionNotes.frame(width: 335, alignment: .leading).padding()
                }
            }
            if review.date == nil {
                HStack {
                    Text(workspace.stoppingSmartScan ? "Stopping scan…" : workspace.recheckingPreview ? "Rechecking marked files…"
                        : workspace.deepPaused ? "Scan paused. Resume after closing this review."
                        : "Scanning · Results may change. All marks will be checked again.")
                        .font(.callout).foregroundStyle(.secondary)
                    Spacer()
                    Button("Cancel Scan") { workspace.cancel() }
                        .disabled(workspace.stoppingSmartScan)
                        .help("Stop the scan and discard early choices.")
                }
            } else if let notice = review.notice ?? workspace.previewNotice {
                Text(notice).font(.callout).fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                TextField("Filename, app or path", text: $review.filter.search).textFieldStyle(.roundedBorder)
                    .accessibilityLabel("Search cleanup files")
                Picker("Category", selection: $review.filter.category) {
                    Text("All categories").tag(SmartCleanup.Category?.none)
                    ForEach(categories, id: \.self) { Text($0.rawValue).tag(Optional($0)) }
                }.labelsHidden().fixedSize()
                Picker("Sort", selection: $review.filter.order) {
                    ForEach(CareReviewIndex.Order.allCases, id: \.self) { Text($0.title).tag($0) }
                }.labelsHidden().fixedSize()
                Button("Reset") { review.filter = .init() }
            }
            if let issue { Text(issue).foregroundStyle(.orange) }
            if review.ready {
                pageControls.disabled(!ready)
                if review.matches.isEmpty {
                    ContentUnavailableView("No matches", systemImage: "magnifyingglass",
                                           description: Text("Try a different search or reset the filters. Your marks are preserved."))
                } else {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 0) {
                            let sections = review.sections
                            ForEach(review.visible) { row in
                                resultRow(row, in: sections[row.section]).disabled(!ready).overlay(alignment: .bottom) { Divider() }
                            }
                        }.scrollTargetLayout()
                    }
                    .scrollPosition(id: $review.top, anchor: .top)
                    .onChange(of: review.top) { workspace.interactingWithPreview() }
                }
                totals
            } else {
                Spacer()
                if issue == nil { ProgressView("Preparing results…").frame(maxWidth: .infinity) }
                Spacer()
            }
            HStack {
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Save Draft…") { save(confirm: false) }.disabled(!ready)
                if saving { ProgressView().controlSize(.small) }
                if let savedUntil {
                    Text("Snapshot saved until \(savedUntil.formatted(date: .abbreviated, time: .shortened))")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Button("Keep Selection") {
                    if review.hiddenCount > 0 { confirmHidden = true } else { workspace.applyCareFiles(review) }
                }.buttonStyle(.borderedProminent).disabled(!ready)
            }
        }
        .frame(width: 742, height: 498).padding(20)
        .interactiveDismissDisabled(saving)
        .disabled(saving)
        .alert(previous == nil ? "Save this review for seven days?" : "Replace the saved Smart Care review?",
               isPresented: $confirmingSave) {
            Button("Cancel", role: .cancel) {}
            Button(previous == nil ? "Save Draft" : "Replace Draft") { save(confirm: true) }
        } message: {
            Text("This Mac will store your search, filters, page, first visible path and up to 4,096 marked paths with identity and keeper details, including hidden marks. No contents, permissions or approvals are saved. Resume requires a fresh local scan.")
        }
        .alert("Keep marks outside this filter?", isPresented: $confirmHidden) {
            Button("Cancel", role: .cancel) {}
            Button("Keep All Marks") { workspace.applyCareFiles(review) }
        } message: {
            Text("\(review.hiddenCount) marked items are outside the results. Reset filters to inspect them. Keeping marks moves nothing.")
        }
        .task(id: request) { await update(request) }
    }

    private var request: Request {
        Request(filter: review.filter, date: review.date, paused: workspace.deepPaused)
    }

    private var protectionNotes: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("What stays in place", systemImage: "lock").font(.headline)
            Text("Ignored paths, managed disks, backups and Xcode archives stay out of cleanup. Similar images need a separate review.")
            Text("Every exact group keeps a copy. Unreadable copies and groups with uncertain or different metadata stay out of this plan.")
            if let report = workspace.care, report.date == review.date, let copies = report.smart.duplicates {
                Text("\(copies.groups.count) groups compared · \(copies.groups.count { $0.copyProtection != nil }) protected by metadata")
            }
            Text("App labels come from local paths, tools or download metadata. They do not prove ownership.")
        }.fixedSize(horizontal: false, vertical: true)
    }

    private var totals: some View {
        HStack {
            Text("\(selection.count.formatted()) marked · \(bytes(selection.bytes)) across all pages").bold()
            Spacer()
            if review.hiddenCount > 0 { Text("\(review.hiddenCount) outside filter").foregroundStyle(.orange) }
        }.monospacedDigit()
    }

    private var pageControls: some View {
        let items = review.visible.map(\.item)
        let session = selection
        let marked = items.count { session[$0.url] != nil }
        return HStack {
            Text("\(review.matches.count.formatted()) matches · \(marked) of \(items.count) marked here").monospacedDigit()
            Spacer()
            Button("Mark Page") { mark(items, in: session, selected: true) }.disabled(marked == items.count)
            Button("Unmark Page") { mark(items, in: session, selected: false) }.disabled(marked == 0)
            Button { changePage(-1) } label: { Image(systemName: "chevron.left") }
                .accessibilityLabel("Previous page").disabled(review.page == 0)
            Text("\(review.page + 1) / \(review.pages)").monospacedDigit()
            Button { changePage(1) } label: { Image(systemName: "chevron.right") }
                .accessibilityLabel("Next page").disabled(review.page + 1 >= review.pages)
        }
    }

    private func mark(_ items: [SmartCleanup.Entry], in session: Workspace.PreviewSelection, selected: Bool) {
        guard ready, selection === session,
              items.elementsEqual(review.visible, by: { $0.url == $1.id }) else { return }
        workspace.interactingWithPreview()
        session.set(items, selected: selected)
    }

    private func changePage(_ delta: Int) {
        workspace.interactingWithPreview()
        review.page = min(max(review.page + delta, 0), review.pages - 1)
        review.top = review.visible.first?.id
    }

    private func resultRow(_ row: CareReviewIndex.Row, in section: SmartCleanup.Section) -> some View {
        let file = row.item
        let session = selection
        return HStack {
            Toggle(isOn: Binding(get: { session[file.url] != nil }, set: { value in
                guard ready, selection === session, review.visible.contains(where: { $0.id == file.url }) else { return }
                workspace.interactingWithPreview()
                session.set([file], selected: value)
            })) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(file.title).fontWeight(.medium)
                    Text(shortPath(file.url)).help(file.url.path)
                    Text([section.id.rawValue, row.source == file.title ? nil : row.source,
                          row.modified?.formatted(date: .abbreviated, time: .omitted) ?? "Date unknown"]
                        .compactMap { $0 }.joined(separator: " · ")).font(.caption).foregroundStyle(.secondary)
                    if let keeper = file.keeper {
                        Label("Keeping \(shortPath(keeper.url))", systemImage: "lock").font(.callout).help(keeper.url.path)
                    }
                }.lineLimit(1).truncationMode(.middle)
            }.toggleStyle(.checkbox)
            Spacer()
            Text(bytes(file.bytes)).monospacedDigit()
            InsightButton(url: file.url) { section.insight(for: file) }
            RevealButton(url: file.url)
        }.padding(.vertical, 7)
    }

    private func save(confirm: Bool) {
        guard ready, !saving, workspace.careFiles?.id == review.id, workspace.rulesAreCurrent() else { return }
        saving = true
        issue = nil
        let scanner = workspace.scanner
        Task {
            defer { saving = false }
            do {
                if !confirm {
                    previous = try await scanner.careDraft()
                    confirmingSave = true
                    return
                }
                let position = review.currentPosition
                let saved = try await scanner.saveCareDraft(sections: review.sections, picks: selection.picks,
                                                            options: review.options, position: position, replacing: previous)
                savedUntil = saved.expires
            } catch { issue = "Couldn’t save the draft. " + error.localizedDescription }
        }
    }

    private func update(_ request: Request) async {
        do {
            issue = nil
            workspace.interactingWithPreview()
            if !request.filter.search.isEmpty { try await Task.sleep(for: .milliseconds(120)) }
            repeat {
                try Task.checkCancellation()
                try await review.refresh(request.filter, rules: workspace.ignored)
                guard request.date == nil, !request.paused, workspace.busy == .overview else { return }
                try await Task.sleep(for: .milliseconds(workspace.reviewInterval))
            } while true
        } catch is CancellationError {
        } catch { issue = error.localizedDescription }
    }
}

struct CareDraftBanner: View {
    let workspace: Workspace
    @State private var draft: CareDraft?
    @State private var problem: String?
    @State private var resume = false
    @State private var forget = false
    @State private var deleting = false

    var body: some View {
        VStack {
            if draft != nil || problem != nil {
                HStack {
                    VStack(alignment: .leading, spacing: 4) {
                        Label("Saved Smart Care review", systemImage: "bookmark").font(.headline)
                        if let problem {
                            Text(problem).foregroundStyle(.orange)
                        } else if let draft {
                            Text("\(draft.isQuick ? "Quick" : "Deep") Scan · \(draft.count) marks · expires \(draft.expires.formatted())")
                                .font(.callout).foregroundStyle(.secondary)
                        }
                    }
                    Spacer()
                    Button("Forget Draft…") { forget = true }
                    if draft != nil { Button("Resume Draft…") { resume = true }.buttonStyle(.borderedProminent) }
                }.padding(14).panel(12).disabled(workspace.locked || deleting)
            }
        }.task {
            do { draft = try await workspace.scanner.careDraft() }
            catch { problem = "Couldn’t read the saved review. You can forget it without changing any files under review." }
        }
        .alert("Recheck the saved review?", isPresented: $resume) {
            Button("Cancel", role: .cancel) {}
            Button("Scan Again & Review") {
                if let draft { workspace.resumeCareDraft(draft) }
            }
        } message: {
            Text("A fresh local scan uses your current checks, folders and exclusions. On success it replaces the current Smart Care result and selections. Review the verified marks before confirming cleanup. No online update checks will run.")
        }
        .alert("Forget this Smart Care draft?", isPresented: $forget) {
            Button("Cancel", role: .cancel) {}
            Button("Forget Draft", role: .destructive) {
                deleting = true
                Task {
                    defer { deleting = false }
                    do {
                        if let draft { try await workspace.scanner.forgetCareDraft(draft) }
                        else { try await workspace.scanner.forgetDamagedCareDraft() }
                        draft = nil
                        problem = nil
                    } catch { problem = error.localizedDescription }
                }
            }
        } message: { Text("Only the saved review is removed. Your files and recovery receipts stay in place.") }
    }
}
