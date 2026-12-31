import SwiftUI
import QuickLook
import CoveCore

struct Review: View {
    let workspace: Workspace
    let report: Report
    @State private var category: Kind?
    @State private var search = ""
    @State private var matches: (text: String, ids: Set<URL>)?
    @State private var preview: URL?
    @State private var expanded = Set<URL>()
    private var copies: Bool { report.scope.page == .duplicates }
    private var picked: [URL: Int64] { workspace.picks[report.scope.page] ?? [:] }
    private var preference: CopySelection { workspace.maintenance.copySelection }

    var body: some View {
        VStack(alignment: .leading, spacing: 15) {
            ReportLine(report: report)
            if copies, let coverage = report.duplicateCoverage {
                if report.skipped > 0 {
                    HStack {
                        DuplicateIssues(coverage: coverage)
                        Spacer()
                        Button("Retry Comparisons") { workspace.retryComparisons(report) }
                            .disabled(workspace.locked)
                            .help("Refresh all folders. Only selections with the same verified keeper can carry over.")
                    }
                } else if let checked = coverage.rechecked {
                    Text("Rechecked \(checked.formatted()) files including keepers. Review selections again before moving files.")
                        .font(.callout).foregroundStyle(.secondary)
                }
            }
            if let index = report.duplicateIndex, !index.complete {
                ContentUnavailableView(index.inventoryDone ? "Checking content" : "Partial folder inventory",
                    systemImage: "pause.circle", description: Text("Continue the scan to rank groups. Completed passes are saved locally."))
            } else if report.groups.isEmpty {
                if report.duplicateIndex != nil && !picked.isEmpty {
                    ReviewFooter(workspace: workspace, report: report, detail: "All marks are outside these results.")
                }
                ContentUnavailableView(report.skipped == 0 ? "No matches found" : "No matches in readable files",
                    systemImage: "doc.text.magnifyingglass",
                    description: Text(report.skipped == 0 ? "No files matched this scan’s criteria." : "Open scan details for skipped locations."))
            } else {
                let filtering = !search.isEmpty && matches?.text != search
                let visible = report.groups.filter { group in
                    (category == nil || category == group.kind) && (search.isEmpty || matches?.ids.contains(group.id) == true)
                }
                HStack {
                    if copies {
                        Text(filtering ? "Filtering…" : visible.count == 1 ? "1 matching group" : "\(visible.count.formatted()) matching groups")
                            .font(.title3.bold())
                        Spacer()
                        CopyPreference(workspace: workspace).disabled(workspace.locked)
                        smartSelection(visible).disabled(filtering || workspace.locked)
                    } else {
                        Picker("Category", selection: $category) {
                            Text("All").tag(Kind?.none)
                            ForEach([Kind.caches, .logs, .installers], id: \.self) { kind in
                                Text(kind.rawValue).tag(Optional(kind))
                            }
                        }.pickerStyle(.segmented).labelsHidden().frame(maxWidth: 390)
                        Spacer()
                    }
                    if report.duplicateIndex == nil {
                        TextField("Filter groups", text: $search).textFieldStyle(.roundedBorder).frame(width: 180)
                    }
                }
                Text(copies
                    ? "Smart Select skips protected groups and existing choices. Ties in modification time are broken by path. This preference applies to the next Smart Scan."
                    : "Caches and logs ≥ 30 days old · Installers ≥ 7 days old. Quit affected apps before cleanup.")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                if filtering {
                    ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    results(visible)
                }
                ReviewFooter(workspace: workspace, report: report, detail: search.isEmpty && category == nil
                    ? "Review paths before moving anything to Trash." : "Includes selections hidden by filters.")
                    .disabled(filtering)
            }
        }
        .quickLookPreview($preview)
        .task(id: search) {
            if search.isEmpty { matches = nil; return }
            let query = search
            do { try await Task.sleep(for: .milliseconds(160)) } catch { return }
            let ids = await Self.matching(report.groups, query)
            if !Task.isCancelled { matches = (query, ids) }
        }
    }

    private func smartSelection(_ visible: [CoveCore.Group]) -> some View {
        let selected = picked
        return Button("Smart Select") {
            var next = picked
            for group in visible {
                let proposed = preference.select(in: [group], addingTo: next)
                if report.duplicateIndex != nil && proposed.count > DuplicateDraft.limit { continue }
                next = proposed
            }
            workspace.picks[.duplicates] = next
        }
        .fixedSize()
        .disabled(!visible.contains { group in group.copyProtection == nil && group.files.allSatisfy { selected[$0.url] == nil } })
        .help("Select extra copies in shown groups with no existing selections.")
    }

    private func results(_ visible: [CoveCore.Group]) -> some View {
        ScrollView {
            LazyVStack(spacing: 0) {
                if visible.isEmpty {
                    ContentUnavailableView("No groups match this filter", systemImage: "magnifyingglass")
                }
                ForEach(visible) { group in
                    groupRow(group)
                    Divider().padding(.leading, 14)
                }
            }
        }
        .panel(12).clipShape(RoundedRectangle(cornerRadius: 12))
    }

    private nonisolated static func matching(_ groups: [CoveCore.Group], _ text: String) async -> Set<URL> {
        var ids = Set<URL>()
        for group in groups {
            if Task.isCancelled { break }
            if group.title.localizedCaseInsensitiveContains(text) ||
                group.files.contains(where: { Task.isCancelled || $0.url.path.localizedCaseInsensitiveContains(text) }) {
                ids.insert(group.id)
            }
        }
        return ids
    }

    @ViewBuilder private func groupRow(_ group: CoveCore.Group) -> some View {
        let open = expanded.contains(group.id)
        let selected = picked
        let chosenFiles = group.files.lazy.filter { selected[$0.url] != nil }
        let count = selected.isEmpty ? 0 : chosenFiles.count
        let all = count == group.files.count
        HStack(spacing: 12) {
            if !copies {
                Button {
                    var next = selected
                    for item in group.files { next[item.url] = all ? nil : item.allocated }
                    workspace.picks[report.scope.page] = next
                } label: {
                    Image(systemName: all ? "checkmark.square.fill" : count == 0 ? "square" : "minus.square.fill")
                        .font(.system(size: 16)).foregroundStyle(count == 0 ? Color.secondary : .ocean)
                }.buttonStyle(.plain)
                    .accessibilityLabel("\(all ? "Deselect" : "Select") group \(group.title)")
                    .accessibilityValue("\(count) selected")
            }
            Button {
                if open { expanded.remove(group.id) } else { expanded.insert(group.id) }
            } label: {
                HStack(spacing: 11) {
                    Image(systemName: open ? "chevron.down" : "chevron.right")
                        .frame(width: 13).font(.caption.bold()).foregroundStyle(.secondary)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(group.title).font(.headline).lineLimit(1).truncationMode(.middle)
                        Text("\(group.kind.rawValue)  ·  \(group.files.count.formatted()) \(group.files.count == 1 ? "file" : "files")")
                            .font(.callout).foregroundStyle(.secondary)
                    }
                    Spacer()
                    if let protection = group.copyProtection {
                        Label("Protected", systemImage: "lock").foregroundStyle(.secondary).help(protection.rawValue)
                    } else if copies {
                        let amount = count == 0 ? preference.savings(in: group) : chosenFiles.reduce(0) { $0 + $1.allocated }
                        VStack(alignment: .trailing, spacing: 4) {
                            Text(bytes(amount)).monospacedDigit().fontWeight(.medium)
                            Text(count == 0 ? "Suggested extras" : "\(count) selected")
                                .font(.callout).foregroundStyle(count == 0 ? Color.secondary : .ocean)
                        }
                    } else {
                        if count > 0 { Text("\(count) selected").foregroundStyle(Color.ocean).font(.callout) }
                        Text(bytes(group.bytes)).monospacedDigit().fontWeight(.medium)
                    }
                }.contentShape(Rectangle())
            }.buttonStyle(.plain).accessibilityHint("Show or hide individual files")
        }
        .padding(.horizontal, 16).frame(height: 62)
        if open {
            let suggestion = preference.keeper(in: group)
            LazyVStack(spacing: 0) {
                if let protection = group.copyProtection {
                    Label(protection.rawValue, systemImage: "lock")
                        .font(.callout).foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading).padding(12)
                } else if let suggestion {
                    let kept = count == 0 ? suggestion : group.files.first { selected[$0.url] == nil }
                    if let kept {
                        let reason = group.splitKeeper != nil ? "Locked first path across all sections" : kept == suggestion ? preference.reason(for: kept) : "Your selection"
                        Text("\(count == 0 ? "Suggested" : "Retained for comparison") · \(reason) · \(shortPath(kept.url))")
                            .font(.callout).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle).help(kept.url.path)
                            .frame(maxWidth: .infinity, alignment: .leading).padding(12)
                    }
                }
                ForEach(group.files) { file in
                    let chosen = selected[file.url] != nil
                    let keep = group.splitKeeper == file.url || (copies && !chosen && count == group.files.count - 1)
                    HStack {
                        Toggle("Select \(file.url.lastPathComponent)", isOn: Binding(get: { chosen }, set: { on in
                            guard !on || report.duplicateIndex == nil || picked.count < DuplicateDraft.limit else { return }
                            workspace.picks[report.scope.page, default: [:]][file.url] = on ? file.allocated : nil
                        })).toggleStyle(.checkbox).labelsHidden().disabled(keep || group.copyProtection != nil)
                        FileLine(file: file, workspace: workspace)
                        if copies {
                            if keep {
                                Label("Kept", systemImage: "lock").font(.callout).foregroundStyle(.secondary)
                            } else if group.copyProtection == nil && group.splitKeeper == nil {
                                Button("Keep Only") {
                                    var next = picked
                                    CopySelection.keepOnly(file, in: group, selection: &next)
                                    if report.duplicateIndex == nil || next.count <= DuplicateDraft.limit { workspace.picks[.duplicates] = next }
                                    else { workspace.error = "Review up to 512 marked copies per batch." }
                                }
                                .controlSize(.small).help("Select every other copy in this group for review.")
                                .accessibilityLabel("Keep only \(shortPath(file.url))")
                            }
                            QuickLookButton(file: file, workspace: workspace, preview: $preview)
                        }
                        InsightButton(url: file.url) { report.insight(for: file, kind: group.kind) }
                        RevealButton(url: file.url)
                    }.padding(.horizontal, 18).padding(.leading, 20).frame(height: 54)
                }
            }
            .background(.primary.opacity(0.032))
        }
    }
}

struct QuickLookButton: View {
    let file: FileItem
    let workspace: Workspace
    @Binding var preview: URL?

    var body: some View {
        Button {
            guard file.isCurrent() else {
                workspace.error = "This file changed or is no longer accessible. Scan again."
                return
            }
            preview = file.url
        } label: { Image(systemName: "eye").frame(width: 20, height: 22) }
            .buttonStyle(.borderless).help("Quick Look")
            .accessibilityLabel("Preview \(file.url.lastPathComponent)")
    }
}

struct FileLine: View {
    let file: FileItem
    var workspace: Workspace?
    var lastUsed: String?
    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(file.url.lastPathComponent).lineLimit(1).truncationMode(.middle)
            Text(shortPath(file.url.deletingLastPathComponent())).lineLimit(1)
                .truncationMode(.middle).font(.callout).foregroundStyle(.secondary)
        }.help(file.url.path)
        Spacer()
        Text(lastUsed ?? file.modified.formatted(date: .abbreviated, time: .omitted))
            .foregroundStyle(.secondary).font(.callout)
            .help(lastUsed.map { "Last used · \($0)" } ?? "Last modified")
        Text(bytes(file.allocated)).monospacedDigit().frame(minWidth: 70, alignment: .trailing)
        if let workspace { IgnoreButton(workspace: workspace, url: file.url) }
    }
}

struct RevealButton: View {
    let url: URL
    var body: some View {
        Button { reveal(url) } label: { Image(systemName: "magnifyingglass").frame(width: 20, height: 22) }
            .buttonStyle(.borderless).help("Reveal in Finder").accessibilityLabel("Reveal \(url.lastPathComponent) in Finder")
    }
}

struct ReviewFooter: View {
    let workspace: Workspace
    let report: Report
    let detail: String

    var body: some View {
        let page = report.scope.page
        let items = workspace.picks[page] ?? [:]
        HStack {
            VStack(alignment: .leading, spacing: 3) {
                Text("\(items.count.formatted()) selected · \(bytes(items.values.reduce(0, +))) on disk")
                    .font(.headline).monospacedDigit()
                    .help("Moving items to Trash doesn’t free space immediately.")
                if report.duplicateIndex != nil {
                    let shown = report.groups.flatMap(\.files).count { items[$0.url] != nil }
                    Text("\(items.count-shown) outside this page · 512 marks maximum").foregroundStyle(.secondary)
                }
                Text(detail).font(.callout).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer()
            Button(page == .duplicates ? "Clear All" : "Clear") { workspace.picks[page] = [:] }.disabled(items.isEmpty)
            Button("Review Selection…") {
                if report.duplicateIndex != nil { workspace.reviewIndexed(report); return }
                workspace.plan = TrashPlan(report: report, selection: Set(items.keys))
                if workspace.plan == nil { workspace.error = "Review your selection and leave one file in each matching group." }
            }
            .buttonStyle(.borderedProminent).controlSize(.large)
            .disabled(items.isEmpty || workspace.locked)
        }
    }
}

struct DuplicateIssues: View {
    let coverage: DuplicateCoverage

    var body: some View {
        DisclosureGroup("Why some copies couldn’t be checked") {
            ScrollView {
                VStack(alignment: .leading, spacing: 6) {
                    if coverage.inventorySkips > 0 {
                        Text("Skipped while reading folders · \(coverage.inventorySkips). Check folder access and scan details.")
                    }
                    ForEach(Duplicates.Issue.allCases, id: \.self) { issue in
                        if let count = coverage.counts[issue] {
                            Text("\(issue.rawValue) · \(count)").bold()
                            Text(issue.guidance)
                            if let example = coverage.examples[issue] {
                                Text(shortPath(example)).foregroundStyle(.secondary)
                                    .lineLimit(1).truncationMode(.middle).textSelection(.enabled).help(example.path)
                            }
                        }
                    }
                    Text("Retry refreshes the folder list and checks keepers again. Use Rescan for a full comparison.")
                }.frame(maxWidth: .infinity, alignment: .leading)
            }.frame(maxHeight: 170)
        }.font(.callout)
    }
}

struct SavedDuplicates: View {
    @State private var deepen = false
    let workspace: Workspace
    @State private var forget = false
    @State private var restart = false
    @State private var query = DuplicateIndex.Query()
    @State private var saving = false

    var body: some View {
        let target = workspace.page
        let visual = target == .similar
        let report = workspace.reports[target]
        let marked = workspace.picks[target]?.isEmpty == false
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                if let index = report?.duplicateIndex, let root = report?.roots.first {
                    if index.complete {
                        Button("Previous") { workspace.duplicatePass(root, .page(index.page - 1)) }.disabled(index.page == 0)
                        Text("\(index.page + 1) / \(index.pages)")
                        Button("Next") { workspace.duplicatePass(root, .page(index.page + 1)) }.disabled(index.page+1 >= index.pages)
                    } else {
                        Button("Continue Scan") { workspace.duplicatePass(root, .resume) }
                    }
                    if visual && index.complete && index.deepComparisons == nil {
                        Button("Deep Compare…") { deepen = true }.disabled(marked)
                            .confirmationDialog("Rebuild groups and recheck saved marks? Changed pairs will be dropped. This may take time. Resume with the same folder.", isPresented: $deepen, titleVisibility: .visible) {
                                Button("Compare rotations and crops") { workspace.duplicatePass(root, .deepen) }
                            }
                    }
                    Button("Refresh Files") { workspace.duplicatePass(root, .refresh) }.disabled(marked)
                } else {
                    Button("Start or Resume Saved Scan…") { workspace.chooseFolder(target, checkpoint: .resume) }
                }
                Spacer()
                Button("Replace Scan…") { restart = true }
                    .disabled(marked)
                    .confirmationDialog("Replace the saved scan after choosing a folder?", isPresented: $restart) {
                        Button("Choose Folder…") { workspace.chooseFolder(target, checkpoint: .refresh) }
                    }
                Button("Forget…") { forget = true }
                    .disabled(marked)
                    .confirmationDialog("Clear the saved index and close this review? Your files stay in place.", isPresented: $forget) {
                        Button("Clear Index", role: .destructive) { workspace.duplicatePass(nil, .forget) }
                    }
            }.disabled(workspace.locked)
            if let report, let index = report.duplicateIndex, let root = report.roots.first {
                HStack {
                    TextField("Search all indexed paths", text: $query.text).textFieldStyle(.roundedBorder)
                        .onSubmit { workspace.duplicatePass(root, .page(0), query: query) }
                    Picker("Filter", selection: $query.filter) {
                        ForEach(DuplicateIndex.Query.Filter.allCases.filter { visual || ($0 != .photos && $0 != .screenshots && $0 != .megabyte) }, id: \.self) { Text($0.rawValue) }
                    }.labelsHidden()
                    Button("Apply") { workspace.duplicatePass(root, .page(0), query: query) }
                    Button("Save Draft…") { saving = true }
                        .confirmationDialog("Save or replace paths, keeper identities, filter and page until the seven-day index expires?", isPresented: $saving, titleVisibility: .visible) {
                            Button("Save Draft") {
                                if let draft = workspace.indexedSelection(report) { workspace.duplicatePass(root, .save(draft)) }
                            }
                        }.disabled(query != index.query)
                    if index.hasDraft {
                        Button("Restore") { workspace.duplicatePass(root, .restore) }.disabled(marked)
                        Button("Clear Draft") { workspace.duplicatePass(root, .discard) }
                    }
                }.onAppear { query = index.query }.disabled(workspace.locked)
                if let note = workspace.duplicateNotice[target] { Text(note) }
                if query != index.query { Text("Apply to update results.").foregroundStyle(.orange) }
                Text("Started \(index.started.formatted()) · \(index.indexed) indexed · \(index.reused) fingerprints reused · \(index.remaining) waiting to hash")
                if visual {
                    Picker("Rank groups by", selection: Binding(get: { query.order ?? .savings }, set: { query.order = $0 })) {
                        ForEach(DuplicateIndex.Query.Order.allCases, id: \.self) { Text($0.rawValue) }
                    }.fixedSize().disabled(workspace.locked)
                    if let count = index.deepComparisons {
                        Text("Deep review · \(count) comparisons · \(index.reusedComparisons) cached reads · first image retained · uncertain pairs are inspection only")
                    }
                    Text("\(index.checked) fingerprinted · \(index.candidates) groups · \(index.limited) crowded searches truncated · \(report.skipped) skipped. Visual matches can be different images. Review each before Trash.")
                } else if index.complete {
                    Text("\(index.checked) hashed · \(index.candidates) matching groups · \(index.oversized) split with a fixed keeper · Smart Select marks this page")
                } else if index.inventoryDone {
                    Text("Up to 128 files per pass · about \((index.remaining+127)/128) more passes to hash")
                } else {
                    Text("Up to 2,000 entries per pass. Total unknown until discovery finishes.")
                }
            } else {
                Text(visual ? "Optional seven-day local index with paths and 16×16 color samples. Visual similarity does not establish identical contents." : "Optional seven-day local index for documents, media and archives. Choose the same folder to resume.")
            }
        }.font(.callout).padding(.vertical, 6)
    }
}
