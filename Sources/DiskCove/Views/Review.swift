import SwiftUI
import CoveCore

struct Review: View {
    let workspace: Workspace
    let report: Report
    @State private var category: Kind?
    @State private var search = ""
    @State private var matches: Set<URL>?
    @State private var expanded = Set<URL>()
    private var copies: Bool { report.scope.page == .duplicates }
    private var picked: [URL: Int64] { workspace.picks[report.scope.page] ?? [:] }

    var body: some View {
        VStack(alignment: .leading, spacing: 15) {
            ReportLine(report: report)
            if report.groups.isEmpty {
                ContentUnavailableView(report.skipped == 0 ? "No matches found" : "No matches in readable files",
                    systemImage: "doc.text.magnifyingglass",
                    description: Text(report.skipped == 0 ? "No files matched this scan’s criteria." : "Open scan details for skipped locations."))
            } else {
                HStack {
                    if copies {
                        Text(report.groups.count == 1 ? "1 matching group" : "\(report.groups.count.formatted()) matching groups").font(.title3.bold())
                    } else {
                        Picker("Category", selection: $category) {
                            Text("All").tag(Kind?.none)
                            ForEach([Kind.caches, .logs, .installers], id: \.self) { kind in
                                Text(kind.rawValue).tag(Optional(kind))
                            }
                        }.pickerStyle(.segmented).labelsHidden().frame(maxWidth: 390)
                    }
                    Spacer()
                    TextField("Filter groups", text: $search).textFieldStyle(.roundedBorder).frame(width: 180)
                }
                Text(copies
                    ? "Choose copies to move. At least one must stay. Tags, resource forks and metadata can differ."
                    : "Caches and logs ≥ 30 days old · Installers ≥ 7 days old. Quit affected apps before cleanup.")
                    .font(.callout).foregroundStyle(.secondary)
                results
                ReviewFooter(workspace: workspace, report: report, detail: search.isEmpty && category == nil
                    ? "Review paths before moving anything to Trash." : "Includes selections hidden by filters.")
            }
        }
    }

    private var results: some View {
        let visible = report.groups.filter { group in
            (category == nil || category == group.kind) && (matches?.contains(group.id) ?? true)
        }
        return ScrollView {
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
        .task(id: search) {
            if search.isEmpty { matches = nil; return }
            try? await Task.sleep(for: .milliseconds(160))
            guard !Task.isCancelled else { return }
            let result = await Self.matching(report.groups, search)
            if !Task.isCancelled { matches = result }
        }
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
        let count = selected.isEmpty ? 0 : group.files.reduce(0) { $0 + (selected[$1.url] != nil ? 1 : 0) }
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
                    if count > 0 { Text("\(count) selected").foregroundStyle(Color.ocean).font(.callout) }
                    Text(bytes(group.bytes)).monospacedDigit().fontWeight(.medium)
                }.contentShape(Rectangle())
            }.buttonStyle(.plain).accessibilityHint("Show or hide individual files")
        }
        .padding(.horizontal, 16).frame(height: 62)
        if open {
            LazyVStack(spacing: 0) {
                ForEach(group.files) { file in
                    let chosen = selected[file.url] != nil
                    let keep = copies && !chosen && count == group.files.count - 1
                    HStack {
                        Toggle("Select \(file.url.lastPathComponent)", isOn: Binding(get: { chosen }, set: { on in
                            workspace.picks[report.scope.page, default: [:]][file.url] = on ? file.allocated : nil
                        })).toggleStyle(.checkbox).labelsHidden().disabled(keep)
                        FileLine(file: file, workspace: workspace)
                        if keep { Label("Keep", systemImage: "lock").font(.callout).foregroundStyle(.secondary) }
                        RevealButton(url: file.url)
                    }.padding(.horizontal, 18).padding(.leading, 20).frame(height: 54)
                }
            }
            .background(.primary.opacity(0.032))
        }
    }
}

struct FileLine: View {
    let file: FileItem
    var workspace: Workspace?
    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(file.url.lastPathComponent).lineLimit(1).truncationMode(.middle)
            Text(shortPath(file.url.deletingLastPathComponent())).lineLimit(1)
                .truncationMode(.middle).font(.callout).foregroundStyle(.secondary)
        }.help(file.url.path)
        Spacer()
        Text(file.modified.formatted(date: .abbreviated, time: .omitted)).foregroundStyle(.secondary).font(.callout)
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
                Text("\(items.count.formatted()) selected · \(bytes(items.values.reduce(0, +)))").font(.headline)
                Text(detail).font(.callout).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer()
            Button("Clear") { workspace.picks[page] = [:] }.disabled(items.isEmpty)
            Button("Review Selection…") {
                workspace.plan = TrashPlan(report: report, selection: Set(items.keys))
                if workspace.plan == nil { workspace.error = "Review your selection and leave one file in each matching group." }
            }
            .buttonStyle(.borderedProminent).controlSize(.large)
            .disabled(items.isEmpty || workspace.locked)
        }
    }
}
