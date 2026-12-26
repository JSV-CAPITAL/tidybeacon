import SwiftUI
import QuickLook
import CoveCore

struct FileReview: View {
    private struct FilterKey: Equatable {
        let query: FileQuery
        let ignored: Int
        let byUsage: Bool
    }

    let workspace: Workspace
    let report: Report
    @State private var query: FileQuery
    @State private var category = Downloads.Category.all
    @State private var byUsage = false
    @State private var dates: [URL: Date]?
    @State private var result: (key: FilterKey, groups: [Downloads.Category: FileQuery.Batch])?
    @State private var preview: URL?

    init(workspace: Workspace, report: Report) {
        self.workspace = workspace
        self.report = report
        var initial = FileQuery()
        if report.scope == .downloads { initial.filter = .all }
        _query = State(initialValue: initial)
    }

    var body: some View {
        let page = report.scope.page
        let key = FilterKey(query: query, ignored: report.ignored, byUsage: byUsage)
        VStack(alignment: .leading, spacing: 12) {
            ReportLine(report: report)
            if page == .files { criteria }
            HStack(spacing: 12) {
                if page == .downloads {
                    Picker("Show", selection: $query.filter) {
                        Text("Large or old").tag(FileQuery.Filter.candidates)
                        Text("100 MB or more").tag(FileQuery.Filter.large)
                        Text("1 GB or more").tag(FileQuery.Filter.huge)
                        Text("90 days or older").tag(FileQuery.Filter.old)
                        Text("365 days or older").tag(FileQuery.Filter.year)
                        Text("All files").tag(FileQuery.Filter.all)
                    }.frame(width: 188)
                }
                Picker("Sort by", selection: $query.order) {
                    ForEach(FileQuery.Order.allCases, id: \.self) { Text($0.rawValue) }
                }.frame(width: 175)
                Spacer()
                TextField("Search file or path", text: $query.search).textFieldStyle(.roundedBorder)
                    .frame(maxWidth: page == .files ? 260 : 210)
            }
            if let result, result.key == key {
                types(result.groups)
                results(result.groups[category], page: page)
            } else {
                VStack(spacing: 12) {
                    if byUsage && dates == nil {
                        ProgressView("Looking up last use in Spotlight…")
                        Button("Use modification dates") { byUsage = false }
                    } else { ProgressView("Filtering files…") }
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .quickLookPreview($preview)
        .task(id: key) {
            if !key.query.search.isEmpty {
                do { try await Task.sleep(for: .milliseconds(160)) } catch { return }
            }
            if key.byUsage && dates == nil {
                do {
                    let found = try await FileQuery.lastUseDates(in: report)
                    guard !Task.isCancelled else { return }
                    dates = found
                } catch { return }
            }
            let groups = await key.query.grouped(in: report, lastUse: key.byUsage ? dates : nil)
            guard !Task.isCancelled else { return }
            result = (key, groups)
        }
    }

    private var criteria: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                Picker("Minimum size", selection: $query.filter.minimumBytes) {
                    Text("Any size").tag(Int64(0))
                    ForEach([10, 50, 100, 500, 1000, 5000], id: \.self) { mb in
                        Text(mb >= 1000 ? "\(mb / 1000) GB+" : "\(mb) MB+").tag(Int64(mb) * 1_000_000)
                    }
                }.labelsHidden().frame(width: 115)
                Picker("Match conditions", selection: $query.filter.requireBoth) {
                    Text("OR").tag(false)
                    Text("AND").tag(true)
                }.labelsHidden().pickerStyle(.segmented).fixedSize()
                    .disabled(query.filter.minimumBytes == 0 || query.filter.minimumDays == 0)
                Picker("Date source", selection: $byUsage) {
                    Text("Modified").tag(false)
                    Text("Last Used").tag(true)
                }.labelsHidden().frame(width: 108)
                Picker("Minimum age", selection: $query.filter.minimumDays) {
                    Text("Any age").tag(0)
                    ForEach([30, 90, 180, 365, 730], id: \.self) { days in
                        Text("\(days) days ago or more").tag(days)
                    }
                }.labelsHidden().frame(width: 174)
                Spacer()
                Button("Reset") { query = FileQuery(); byUsage = false; category = .all }
            }
            if byUsage {
                Text("Spotlight dates can be incomplete. Unknown dates only qualify by size or with no age limit.")
                    .foregroundStyle(.secondary).font(.callout).fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    @ViewBuilder private func results(_ batch: FileQuery.Batch?, page: Page) -> some View {
        let picks = workspace.picks[page] ?? [:]
        let visible = batch?.selectedCount(in: picks) ?? 0
        let hidden = picks.count - visible
        let count = batch?.files.count ?? 0
        HStack {
            Text("\(count.formatted()) \(count == 1 ? "file" : "files") · \(bytes(batch?.total ?? 0))").font(.headline)
            Spacer()
            Text(page == .downloads && query.filter == .candidates
                 ? "At least 100 MB or last modified ≥ 90 days ago"
                 : byUsage ? "Last used · Size on disk" : "Modified · Size on disk")
                .font(.callout).foregroundStyle(.secondary)
            if page == .files, let batch, count > 0 {
                Button(visible == count ? "Deselect Shown" : "Select Shown") {
                    batch.setSelected(visible != count, in: &workspace.picks[page, default: [:]])
                }.disabled(workspace.locked)
            }
        }
        if let batch, !batch.files.isEmpty {
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(batch.files) { file in
                        HStack(spacing: 10) {
                            Toggle("Select \(file.url.lastPathComponent)", isOn: Binding(get: {
                                workspace.picks[page]?[file.url] != nil
                            }, set: { selected in
                                workspace.picks[page, default: [:]][file.url] = selected ? file.allocated : nil
                            })).toggleStyle(.checkbox).labelsHidden()
                            Image(nsImage: NSWorkspace.shared.icon(forFile: file.url.path))
                                .resizable().frame(width: 28, height: 28).accessibilityHidden(true)
                            FileLine(file: file, workspace: workspace,
                                     lastUsed: byUsage ? dates?[file.url]?.formatted(date: .abbreviated, time: .omitted) ?? "Unknown" : nil)
                            QuickLookButton(file: file, workspace: workspace, preview: $preview)
                            RevealButton(url: file.url)
                        }.padding(.horizontal, 14).frame(height: 58)
                        Divider().padding(.leading, 52)
                    }
                }
            }.panel(12).clipShape(RoundedRectangle(cornerRadius: 12))
        } else {
            ContentUnavailableView {
                Label("No matching files", systemImage: "doc.text.magnifyingglass")
            } description: {
                Text(report.files.isEmpty ? "No eligible files in this folder." : "Try a different filter or search.")
            } actions: {
                if !report.files.isEmpty {
                    Button("Show all files") { query.search = ""; query.filter = .all; category = .all }
                }
            }
        }
        ReviewFooter(workspace: workspace, report: report,
                     detail: hidden > 0 ? "\(hidden.formatted()) selected but hidden by filters. Review includes them."
                        : page == .downloads ? "Keep unique copies and eject disk images first."
                        : "Moving synced files can affect other devices.")
    }

    private func types(_ groups: [Downloads.Category: FileQuery.Batch]) -> some View {
        HStack(spacing: 7) {
            ForEach(Downloads.Category.allCases, id: \.self) { type in
                let active = type == category
                let count = groups[type]?.files.count ?? 0
                Button { category = type } label: {
                    VStack(spacing: 4) {
                        Text(type.rawValue).font(.callout.weight(.medium))
                        Text(bytes(groups[type]?.total ?? 0)).font(.headline).monospacedDigit()
                        Text("\(count.formatted()) \(count == 1 ? "file" : "files")").font(.caption)
                            .foregroundStyle(active ? Color.white : .secondary)
                    }
                    .lineLimit(1).minimumScaleFactor(0.8)
                    .frame(maxWidth: .infinity).padding(.vertical, 10)
                    .foregroundStyle(active ? Color.white : .primary)
                    .background(active ? Color.ocean : Color(nsColor: .controlBackgroundColor),
                                in: RoundedRectangle(cornerRadius: 10))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(active ? .isSelected : [])
            }
        }
    }
}
