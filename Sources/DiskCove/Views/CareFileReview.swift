import SwiftUI
import CoveCore

@MainActor
struct CareFileSession: Identifiable {
    let id = UUID()
    let sections: [SmartCleanup.Section]
    let options: CareOptions
    let date: Date?
    let selection: Workspace.PreviewSelection
    let position: CareDraft.Position

    init(sections: [SmartCleanup.Section], options: CareOptions, picks: [URL: Int64], date: Date?,
         position: CareDraft.Position = .init()) {
        self.sections = sections
        self.options = options
        self.date = date
        self.selection = .init(picks)
        self.position = position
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
    let review: CareFileSession

    @State private var filter: CareReviewIndex.Filter
    @State private var applied: CareReviewIndex.Filter?
    @State private var index: CareReviewIndex?
    @State private var matches = [CareReviewIndex.Row]()
    @State private var page = 0
    @State private var top: URL?
    @State private var hiddenCount = 0
    @State private var restoring = true
    @State private var issue: String?
    @State private var confirmHidden = false
    @State private var protection = false
    @State private var saving = false
    @State private var confirmingSave = false
    @State private var previous: CareDraft?
    @State private var savedUntil: Date?
    @Environment(\.dismiss) private var dismiss

    init(workspace: Workspace, review: CareFileSession) {
        self.workspace = workspace
        self.review = review
        let start = review.position
        _filter = State(initialValue: .init(category: start.category, search: start.search,
                                           order: .init(rawValue: start.sort) ?? .original))
    }

    private var selection: Workspace.PreviewSelection { review.selection }
    private var size: Int { SmartCleanup.Section.pageSize }
    private var pages: Int { max(1, (matches.count + size - 1) / size) }
    private var visible: ArraySlice<CareReviewIndex.Row> { matches.dropFirst(page * size).prefix(size) }
    private var ready: Bool { applied == filter && index != nil }
    private var categories: [SmartCleanup.Category] {
        var seen = Set<SmartCleanup.Category>()
        var result = review.sections.map(\.id).filter { seen.insert($0).inserted }
        if let saved = review.position.category, !seen.contains(saved) { result.append(saved) }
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
                Text("Early results only. The scan stays paused until you resume. All marks will be checked again.")
                    .font(.callout).foregroundStyle(.secondary)
            } else if let notice = workspace.previewNotice {
                Text(notice).font(.callout).fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                TextField("Filename, app or path", text: $filter.search).textFieldStyle(.roundedBorder)
                    .accessibilityLabel("Search cleanup files")
                Picker("Category", selection: $filter.category) {
                    Text("All categories").tag(SmartCleanup.Category?.none)
                    ForEach(categories, id: \.self) { Text($0.rawValue).tag(Optional($0)) }
                }.labelsHidden().fixedSize()
                Picker("Sort", selection: $filter.order) {
                    ForEach(CareReviewIndex.Order.allCases, id: \.self) { Text($0.title).tag($0) }
                }.labelsHidden().fixedSize()
                Button("Reset") { filter = .init() }
            }
            if let issue { Text(issue).foregroundStyle(.orange) }
            if ready {
                pageControls
                if matches.isEmpty {
                    ContentUnavailableView("No matches", systemImage: "magnifyingglass",
                                           description: Text("Try a different search or reset the filters. Your marks are preserved."))
                } else {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 0) {
                            ForEach(visible) { row in
                                resultRow(row).overlay(alignment: .bottom) { Divider() }
                            }
                        }.scrollTargetLayout()
                    }
                    .scrollPosition(id: $top, anchor: .top)
                    .id(page)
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
                    if hiddenCount > 0 { confirmHidden = true } else { workspace.applyCareFiles(review) }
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
            Text("\(hiddenCount) marked items are outside the results. Reset filters to inspect them. Keeping marks moves nothing.")
        }
        .task(id: filter) { await update(filter) }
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
            if hiddenCount > 0 { Text("\(hiddenCount) outside filter").foregroundStyle(.orange) }
        }.monospacedDigit()
    }

    private var pageControls: some View {
        let items = visible.map(\.item)
        let marked = items.count { selection[$0.url] != nil }
        return HStack {
            Text("\(matches.count.formatted()) matches · \(marked) of \(items.count) marked here").monospacedDigit()
            Spacer()
            Button("Mark Page") { selection.set(items, selected: true) }.disabled(marked == items.count)
            Button("Unmark Page") { selection.set(items, selected: false) }.disabled(marked == 0)
            Button { top = nil; page -= 1 } label: { Image(systemName: "chevron.left") }
                .accessibilityLabel("Previous page").disabled(page == 0)
            Text("\(page + 1) / \(pages)").monospacedDigit()
            Button { top = nil; page += 1 } label: { Image(systemName: "chevron.right") }
                .accessibilityLabel("Next page").disabled(page + 1 >= pages)
        }
    }

    private func resultRow(_ row: CareReviewIndex.Row) -> some View {
        let file = row.item
        let section = review.sections[row.section]
        return HStack {
            Toggle(isOn: Binding(get: { selection[file.url] != nil },
                                 set: { selection.set([file], selected: $0) })) {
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
                let position = CareDraft.Position(category: filter.category, search: filter.search,
                                                  sort: filter.order.rawValue, page: page, anchor: top ?? visible.first?.id)
                let saved = try await scanner.saveCareDraft(sections: review.sections, picks: selection.picks,
                                                            options: review.options, position: position, replacing: previous)
                savedUntil = saved.expires
            } catch { issue = "Couldn’t save the draft. " + error.localizedDescription }
        }
    }

    private func update(_ requested: CareReviewIndex.Filter) async {
        do {
            issue = nil
            if index == nil {
                let built = try await CareReviewIndex(sections: review.sections, ignoring: workspace.ignored)
                try Task.checkCancellation()
                index = built
            }
            guard let index else { return }
            if !requested.search.isEmpty { try await Task.sleep(for: .milliseconds(140)) }
            let start = review.position
            let result = try await index.review(requested, picks: selection.picks, anchor: restoring ? start.anchor : nil)
            try Task.checkCancellation()
            guard requested == filter else { return }
            matches = result.rows
            hiddenCount = result.hidden
            page = restoring ? min(pages - 1, result.offset.map { $0 / size } ?? start.page) : 0
            top = result.offset == nil ? nil : start.anchor
            restoring = false
            applied = requested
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
