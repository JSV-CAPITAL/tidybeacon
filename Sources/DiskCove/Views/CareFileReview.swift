import SwiftUI
import CoveCore

private struct CareLabels: Sendable {
    let path: String
    let size: String
    let details: String
    let keeper: String?

    init(_ row: CareReviewIndex.Row) {
        path = shortPath(row.id)
        size = bytes(row.item.bytes)
        details = [row.section.id.rawValue, row.source == row.item.title ? nil : row.source,
                   row.modified?.formatted(date: .abbreviated, time: .omitted) ?? "Date unknown"]
            .compactMap { $0 }.joined(separator: " · ")
        keeper = row.item.keeper.map { shortPath($0.url) }
    }

    // Keep formatted labels for just the current, previous and two following pages. No file reads or permission checks.
    static func prepare(_ rows: ArraySlice<CareReviewIndex.Row>, using cached: [URL: Self]) async -> [URL: Self] {
        var labels = [URL: Self]()
        for row in rows {
            if Task.isCancelled { return [:] }
            labels[row.id] = cached[row.id] ?? Self(row)
        }
        return labels
    }
}

@MainActor @Observable
final class CareFileSession: Identifiable {
    let id = UUID()
    @ObservationIgnored private(set) var sections: [SmartCleanup.Section]
    private(set) var categories: [SmartCleanup.Category]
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
    #if DEBUG
    @ObservationIgnored var lastPagePress: ContinuousClock.Instant?
    @ObservationIgnored private(set) var lastPageAction: ContinuousClock.Instant?
    #endif
    func turnPage(_ delta: Int) {
        guard ready, (0..<pages).contains(page + delta) else { return }
        page += delta
        displayPage()
        top = visible.first?.id
        #if DEBUG
        lastPageAction = .now
        #endif
    }
    private var applied: CareReviewIndex.Filter?
    @ObservationIgnored private var index: CareReviewIndex?
    @ObservationIgnored private var indexed = 0
    @ObservationIgnored private var restoring = true
    @ObservationIgnored private var worker: Task<Void, Never>?
    private(set) var closing = false
    @ObservationIgnored private var stopped = false
    @ObservationIgnored private var labels = [URL: CareLabels]()
    var ready: Bool { !stopped && applied == filter }
    var size: Int { SmartCleanup.Section.pageSize }
    var pages: Int { max(1, (matches.count + size - 1) / size) }
    private(set) var visible = ArraySlice<CareReviewIndex.Row>()

    // Keep the list independent of total-count changes on other pages.
    private func displayPage() {
        let next = matches.dropFirst(page * size).prefix(size)
        if !visible.elementsEqual(next, by: { $0 === $1 }) { visible = next }
    }

    init(sections: [SmartCleanup.Section], options: CareOptions, picks: [URL: Int64], date: Date?,
         position: CareDraft.Position = .init()) {
        self.sections = sections
        categories = Self.categories(in: sections)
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
        if !categories.contains(section.id) { categories.append(section.id) }
    }

    private static func categories(in sections: [SmartCleanup.Section]) -> [SmartCleanup.Category] {
        var seen = Set<SmartCleanup.Category>()
        return sections.compactMap { seen.insert($0.id).inserted ? $0.id : nil }
    }

    fileprivate func label(for row: CareReviewIndex.Row) -> CareLabels {
        if let cached = labels[row.id] { return cached }
        let value = CareLabels(row)
        if labels.count < 5 * size { labels[row.id] = value }
        return value
    }

    fileprivate func preparePages() async {
        let current = page
        let first = max(0, page - 1) * size
        let last = min(matches.count, (page + 3) * size)
        let start = date
        // Leave the first frame after a page turn to the visible rows.
        await Task.yield()
        guard !Task.isCancelled, !stopped, current == page, start == date, ready, matches.count >= last else { return }
        let next = await CareLabels.prepare(matches[first..<last], using: labels)
        guard !Task.isCancelled, !stopped, current == page, start == date, ready else { return }
        labels = next
    }

    /// A replacement request cancels and joins the old one, including any download metadata read.
    func run(_ operation: @escaping @MainActor () async -> Void) async {
        guard !stopped, !Task.isCancelled else { return }
        let previous = worker
        previous?.cancel()
        let next = Task {
            await previous?.value
            if !Task.isCancelled { await operation() }
        }
        worker = next
        await withTaskCancellationHandler {
            await next.value
        } onCancel: { next.cancel() }
        if worker == next { worker = nil }
    }

    var autosave = false
    private(set) var snapshot: CareDraft?
    @ObservationIgnored private var savedMarks = [URL: Int64]()
    @ObservationIgnored private var savedPosition: CareDraft.Position?
    @ObservationIgnored private var writing: Task<Void, Never>?

    func save(using scanner: CoveCore.Scanner, replacing previous: CareDraft?, updating: Bool) async throws {
        let position = currentPosition, marks = selection.picks
        snapshot = try await scanner.saveCareDraft(sections: sections, picks: marks, options: options,
                                                   position: position, replacing: previous)
        savedMarks = marks
        savedPosition = position
        autosave = updating
    }

    // Serialize the last edit behind an in-flight periodic save, even if the sheet disappears.
    @discardableResult
    func flush(in workspace: Workspace) -> Task<Void, Never>? {
        guard autosave, let initial = snapshot else { return writing }
        let position = currentPosition, marks = selection.picks
        let pending = writing
        let task = Task { [self, sections] in
            await pending?.value
            guard autosave, savedPosition != position || savedMarks != marks else { return }
            do {
                guard workspace.rulesAreCurrent() else { throw CocoaError(.fileReadUnknown) }
                snapshot = try await workspace.scanner.saveCareDraft(sections: sections, picks: marks, options: options,
                                                                    position: position, replacing: snapshot ?? initial)
                savedMarks = marks
                savedPosition = position
            } catch {
                autosave = false
                workspace.error = "Autosave stopped. The latest changes may be missing. Check the draft before resuming."
            }
        }
        writing = task
        return task
    }

    func close() {
        closing = true
        stop()
    }

    func stop() {
        stopped = true
        worker?.cancel()
    }

    func waitForWorker() async {
        await worker?.value
        #if DEBUG
        workerJoined = .now
        #endif
        await writing?.value
        #if DEBUG
        draftJoined = .now
        #endif
    }

    #if DEBUG
    @ObservationIgnored private(set) var workerJoined: ContinuousClock.Instant?
    @ObservationIgnored private(set) var draftJoined: ContinuousClock.Instant?
    #endif

    var currentPosition: CareDraft.Position {
        .init(category: filter.category, search: filter.search, sort: filter.order.rawValue,
              page: page, anchor: top ?? visible.first?.id)
    }

    func finish(_ report: CareReport, retained: [URL: Int64]) {
        let kept = selection.picks.filter { retained[$0.key] == $0.value }
        let dropped = selection.count - kept.count
        notice = dropped == 0 ? "Scan complete. Marks rechecked. Review your choices before confirming."
            : "Scan complete. Cleared \(dropped) changed or ineligible marks. Review the remaining choices."
        position = ready ? currentPosition : .init()
        selection = .init(kept)
        date = report.date
        sections = report.cleanup.sections
        categories = Self.categories(in: sections)
        // Each displayed row keeps its original section until the validated results replace it.
        labels = [:]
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
        try Task.checkCancellation()
        guard !stopped, request == filter else { return }
        let next = index ?? CareReviewIndex(ignoring: rules)
        index = next
        let sameScope = applied?.category == request.category && applied?.search == request.search
        let anchor = restoring ? position.anchor : sameScope ? currentPosition.anchor : nil
        let result = try await next.review(request, picks: selection.picks, anchor: anchor, including: sections)
        try Task.checkCancellation()
        guard !stopped, start == date, request == filter else { return }
        if ready && matches.count == result.rows.count {
            indexed = end
            return
        }
        // Don't jump back to an outdated anchor if the user scrolled during sorting.
        if ready && anchor != currentPosition.anchor { return }
        let changedFilter = !restoring && !sameScope
        let previousPage = restoring ? position.page : ready ? page : 0
        indexed = end
        matches = result.rows
        if hiddenCount != result.hidden { hiddenCount = result.hidden }
        let destination = min(pages - 1, result.offset.map { $0 / size } ?? previousPage)
        if destination != page { page = destination }
        displayPage()
        let target = changedFilter ? visible.first?.id : result.offset == nil ? nil : anchor
        if target != top { top = target }
        restoring = false
        applied = request
    }
}

// A scroll anchor change must not invalidate filters, totals and the entire sheet.
private struct ReviewRows: View, Equatable {
    let review: CareFileSession
    let workspace: Workspace
    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.review === rhs.review && lhs.workspace === rhs.workspace
    }

    private var selection: Workspace.PreviewSelection { review.selection }
    private var ready: Bool { review.ready && !workspace.recheckingPreview && !workspace.stoppingSmartScan }

    var body: some View {
        @Bindable var review = review
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                ForEach(review.visible) { row in
                    resultRow(row).overlay(alignment: .bottom) { Divider() }
                }
            }.scrollTargetLayout()
        }
        .disabled(!ready)
        .scrollPosition(id: $review.top, anchor: .top)
        .onChange(of: review.top) { workspace.interactingWithPreview() }
    }

    private func resultRow(_ row: CareReviewIndex.Row) -> some View {
        let file = row.item
        let session = selection
        let labels = review.label(for: row)
        return HStack {
            Toggle(isOn: Binding(get: { session[file.url] != nil }, set: { value in
                guard ready, selection === session, review.visible.contains(where: { $0.id == file.url }) else { return }
                workspace.interactingWithPreview()
                session.set([file], selected: value)
            })) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(file.title).fontWeight(.medium)
                    Text(labels.path).help(file.url.path)
                    Text(labels.details).font(.caption).foregroundStyle(.secondary)
                    if let keeper = file.keeper, let path = labels.keeper {
                        Label("Keeping \(path)", systemImage: "lock").font(.callout).help(keeper.url.path)
                    }
                }.lineLimit(1).truncationMode(.middle)
            }.toggleStyle(.checkbox)
            Spacer()
            Text(labels.size).monospacedDigit()
            InsightButton(url: file.url) { row.section.insight(for: file) }
            RevealButton(url: file.url)
        }.padding(.vertical, 7)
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

    private struct Window: Equatable {
        let request: Request
        let page: Int
        let count: Int
        let ready: Bool
    }

    @State private var issue: String?
    @State private var confirmHidden = false
    @State private var protection = false
    @State private var saving = false
    @State private var confirmingSave = false
    @State private var previous: CareDraft?
    @State private var savedUntil: Date?
    private var selection: Workspace.PreviewSelection { review.selection }
    private var ready: Bool {
        review.ready && !workspace.recheckingPreview && !workspace.stoppingSmartScan
    }
    private var categories: [SmartCleanup.Category] {
        var result = review.categories
        if let saved = review.filter.category, !result.contains(saved) { result.append(saved) }
        return result
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Review cleanup files").font(.title2.bold())
                Spacer()
                if !review.closing && !review.ready && !review.matches.isEmpty && !workspace.stoppingSmartScan && issue == nil {
                    Label("Updating results…", systemImage: "arrow.triangle.2.circlepath")
                        .foregroundStyle(.secondary).accessibilityAddTraits(.updatesFrequently)
                }
                Button("Protected items") { protection = true }.popover(isPresented: $protection) {
                    protectionNotes.frame(width: 335, alignment: .leading).padding()
                }
            }
            if review.date == nil {
                HStack {
                    Text(review.closing ? "Closing review… Finishing pending edits." : workspace.stoppingSmartScan ? "Stopping safely… Keeping your early marks in memory." : workspace.recheckingPreview ? "Rechecking marked files…"
                        : workspace.scanControl == .pausing ? "Pausing at the next checkpoint…"
                        : workspace.deepPaused ? "Scan paused. Resume after closing this review."
                        : "Scanning · Close keeps your marks and lets the scan continue.")
                        .font(.callout).foregroundStyle(.secondary).accessibilityAddTraits(.updatesFrequently)
                    Spacer()
                    Button(workspace.stoppingSmartScan ? "Stopping…" : "Stop Scan") { workspace.cancel() }
                        .disabled(workspace.stoppingSmartScan)
                        .help("Keep the latest early marks in memory until you quit. Resume runs fresh checks.")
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
            }.disabled(workspace.stoppingSmartScan)
            if let issue { Text(issue).foregroundStyle(.orange) }
            if workspace.stoppingSmartScan {
                Spacer()
                ProgressView("Waiting for active checks to finish…").frame(maxWidth: .infinity)
                Spacer()
            } else if review.ready || !review.matches.isEmpty {
                pageControls.disabled(!ready)
                if review.matches.isEmpty {
                    ContentUnavailableView("No matches", systemImage: "magnifyingglass",
                                           description: Text("Try a different search or reset the filters. Your marks are preserved."))
                } else {
                    ReviewRows(review: review, workspace: workspace).equatable()
                }
                totals
            } else {
                Spacer()
                if issue == nil { ProgressView("Preparing results…").frame(maxWidth: .infinity) }
                Spacer()
            }
            HStack {
                Button("Discard Changes") { workspace.closeCareFiles(review, discarding: true) }
                    .disabled(workspace.stoppingSmartScan)
                    .help("Close without keeping edits made here. A running scan continues.")
                if review.autosave {
                    Button("Stop Autosave") { review.autosave = false }
                        .help("Keep the last snapshot. Forget it separately in Smart Care.")
                } else {
                    Button("Save Draft…") { save(confirm: false) }.disabled(!ready)
                }
                if saving { ProgressView().controlSize(.small) }
                if let savedUntil {
                    Text("Snapshot saved until \(savedUntil.formatted(date: .abbreviated, time: .shortened))")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Button(review.closing ? "Closing…" : review.date == nil ? "Close Review" : "Keep Selection") {
                    #if DEBUG
                    workspace.closePressed = .now
                    #endif
                    if review.hiddenCount > 0 { confirmHidden = true } else { keepSelection() }
                }.buttonStyle(.borderedProminent).disabled(!ready)
            }
        }
        .frame(width: 742, height: 498).padding(20)
        .interactiveDismissDisabled()
        .disabled(saving || review.closing)
        .alert(previous == nil ? "Save this review for seven days?" : "Replace the saved Smart Care review?",
               isPresented: $confirmingSave) {
            Button("Cancel", role: .cancel) {}
            Button(previous == nil ? "Save Once" : "Replace Once") { save(confirm: true) }
            Button(previous == nil ? "Save & Update While Open" : "Replace & Update While Open") {
                save(confirm: true, updating: true)
            }
        } message: {
            Text("This Mac will store your search, filters, page, first visible path and up to 4,096 marked paths with identity and keeper details, including hidden marks. No contents, permissions or approvals are saved. Resume requires a fresh local scan. Updating checks for changes every two seconds while this review is open. Closing or stopping saves pending edits. Discard keeps the last snapshot.")
        }
        .alert("Keep marks outside this filter?", isPresented: $confirmHidden) {
            Button("Cancel", role: .cancel) {}
            Button("Keep All Marks") { keepSelection() }
        } message: {
            Text("\(review.hiddenCount) marked items are outside the results. Reset filters to inspect them. Keeping marks moves nothing.")
        }
        .task(id: review.autosave) {
            while review.autosave && !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(2)) } catch { return }
                guard ready, workspace.careFiles === review else { continue }
                await review.flush(in: workspace)?.value
                savedUntil = review.snapshot?.expires
            }
        }
        .task(id: request) { [request] in await review.run { await update(request) } }
        .task(id: Window(request: request, page: review.page, count: min(review.matches.count, (review.page + 3) * review.size), ready: ready)) {
            if ready { await review.preparePages() }
        }
    }

    private var request: Request {
        Request(filter: review.filter, date: review.date, paused: workspace.deepPaused)
    }

    private func keepSelection() {
        if review.date == nil { workspace.closeCareFiles(review) }
        else { workspace.applyCareFiles(review) }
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
        #if DEBUG
        review.lastPagePress = .now
        #endif
        guard ready else { return }
        workspace.interactingWithPreview()
        review.turnPage(delta)
    }

    private func save(confirm: Bool, updating: Bool = false) {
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
                try await review.save(using: scanner, replacing: previous, updating: updating)
                savedUntil = review.snapshot?.expires
            } catch { issue = "Couldn’t save the draft. " + error.localizedDescription }
        }
    }

    private func update(_ request: Request) async {
        do {
            issue = nil
            workspace.interactingWithPreview()
            if !request.filter.search.isEmpty { try await Task.sleep(for: .milliseconds(25)) }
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

struct StoppedCareReview: View {
    let workspace: Workspace
    @State private var resume = false
    @State private var discard = false
    @State private var saving = false
    @State private var save = false
    @State private var previous: CareDraft?
    @State private var status: String?


    var body: some View {
        HStack {
            VStack(alignment: .leading, spacing: 3) {
                Label("Stopped scan · \(workspace.stoppedPreviewCount) early marks", systemImage: "stop.circle").font(.headline)
                Text(status ?? "Keep in memory or save for seven days on this Mac.")
                    .font(.callout).foregroundStyle(.secondary)
            }
            Spacer()
            Button("Save Draft…") {
                saving = true
                Task {
                    defer { saving = false }
                    do {
                        previous = try await workspace.scanner.careDraft()
                        save = true
                    } catch { status = "Couldn’t read the saved draft." }
                }
            }
            Button("Discard…") { discard = true }
            Button("Resume Review…") { resume = true }.buttonStyle(.borderedProminent)
        }
        .padding(12).panel(12).padding(.bottom, 10).disabled(workspace.locked)
        .disabled(saving)
        .alert(previous == nil ? "Save interrupted review?" : "Replace the saved Smart Care draft?", isPresented: $save) {
            Button("Cancel", role: .cancel) {}
            Button(previous == nil ? "Save Draft" : "Replace Draft") {
                saving = true
                Task {
                    defer { saving = false }
                    do {
                        try await workspace.saveStoppedPreview(replacing: previous)
                        status = "Saved. Resume Draft in Smart Care after reopening."
                    } catch { status = "Draft not saved. Check access and recheck your marks." }
                }
            }
        } message: {
            Text("Save filters, position and up to 4,096 marked paths including hidden marks and keeper identities locally for seven days. No approval is saved. Resume requires a new scan.")
        }
        .alert("Recheck early marks?", isPresented: $resume) {
            Button("Cancel", role: .cancel) {}
            Button("Scan Again & Review") { workspace.resumeStoppedPreview() }
        } message: {
            Text("A new local scan checks files, retained copies and current exclusions. On success it replaces your previous results and selections. Review marks before confirming cleanup. No online update checks will run.")
        }
        .alert("Discard early marks?", isPresented: $discard) {
            Button("Cancel", role: .cancel) {}
            Button("Discard Marks", role: .destructive) { workspace.forgetStoppedPreview() }
        } message: {
            Text("Your files, previous scan results and any draft saved on this Mac stay in place.")
        }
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
