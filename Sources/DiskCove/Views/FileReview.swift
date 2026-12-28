import SwiftUI
import QuickLook
import CoveCore

struct FileReview: View {
    private struct FilterKey: Equatable {
        let query: FileQuery
        let ignored: Int
        let byUsage: Bool
        let byApp: Bool
    }

    let workspace: Workspace
    let report: Report
    @State private var query: FileQuery
    @State private var category = Downloads.Category.all
    @State private var byApp = false
    @State private var source = Downloads.Source.all
    @State private var sources: [URL: Downloads.Source]?
    @State private var byUsage = false
    @State private var dates: [URL: Date]?
    @State private var result: (key: FilterKey, groups: [Downloads.Category: FileQuery.Batch])?
    @State private var appResult: (key: FilterKey, groups: [Downloads.Source: FileQuery.Batch])?
    @State private var preview: URL?

    init(workspace: Workspace, report: Report) {
        self.workspace = workspace
        self.report = report
        var initial = FileQuery()
        if report.scope == .downloads || report.targetedRescan { initial.filter = .all }
        _query = State(initialValue: initial)
    }

    var body: some View {
        let page = report.scope.page
        let key = FilterKey(query: query, ignored: report.ignored, byUsage: byUsage, byApp: byApp)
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
            if page == .downloads {
                HStack {
                    Picker("Group by", selection: $byApp) {
                        Text("File Type").tag(false)
                        Text("App").tag(true)
                    }.pickerStyle(.segmented).fixedSize()
                    if byApp {
                        Text("App names come from local file metadata and may be missing or inaccurate.")
                            .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            if let appResult, appResult.key == key {
                apps(appResult.groups)
                results(appResult.groups[source], page: page)
            } else if let result, result.key == key {
                types(result.groups)
                results(result.groups[category], page: page)
            } else {
                VStack(spacing: 12) {
                    if byApp && sources == nil {
                        ProgressView("Reading download app names…")
                        Button("Use file types") { byApp = false }
                    } else if byUsage && dates == nil {
                        ProgressView("Looking up last use in Spotlight…")
                        Button("Use modification dates") { byUsage = false }
                    } else { ProgressView("Filtering files…") }
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .quickLookPreview($preview)
        .onAppear {
            if report.scope == .downloads && workspace.showingInstallers {
                category = .installers
                workspace.showingInstallers = false
            }
        }
        .task(id: key) {
            if !key.query.search.isEmpty {
                do { try await Task.sleep(for: .milliseconds(160)) } catch { return }
            }
            if key.byApp {
                if sources == nil {
                    do {
                        let found = try await Downloads.sources(in: report)
                        guard !Task.isCancelled else { return }
                        sources = found
                    } catch { return }
                }
                let groups = await key.query.groupedByApp(in: report, sources: sources ?? [:])
                guard !Task.isCancelled else { return }
                appResult = (key, groups)
                return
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
            if page == .files || byApp, let batch, count > 0 {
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
                            if byApp, source == .all {
                                let label = (sources?[file.url] ?? .unknown).title
                                Text(verbatim: label).font(.callout).foregroundStyle(.secondary)
                                    .lineLimit(1).frame(width: 90, alignment: .leading).help(label)
                            }
                            QuickLookButton(file: file, workspace: workspace, preview: $preview)
                            InsightButton(url: file.url) { report.insight(for: file) }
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
                    Button("Show all files") { query.search = ""; query.filter = .all; category = .all; source = .all }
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
                groupButton(type.rawValue, batch: groups[type], active: type == category) { category = type }
            }
        }
    }

    private func apps(_ groups: [Downloads.Source: FileQuery.Batch]) -> some View {
        let keys = Set(groups.keys).union([source]).subtracting([.all]).sorted {
            let left = groups[$0]?.total ?? 0, right = groups[$1]?.total ?? 0
            return left == right ? $0.title < $1.title : left > right
        }
        return HStack(spacing: 7) {
            groupButton("All apps", batch: groups[.all], active: source == .all) { source = .all }
                .frame(width: 100)
            ScrollView(.horizontal) {
                LazyHStack(spacing: 7) {
                    ForEach(keys, id: \.self) { app in
                        groupButton(app.title, batch: groups[app], active: source == app) { source = app }
                            .frame(minWidth: 100, maxWidth: 154).help(app.title)
                    }
                }
            }.fixedSize(horizontal: false, vertical: true)
        }
    }

    private func groupButton(_ label: String, batch: FileQuery.Batch?, active: Bool, select: @escaping () -> Void) -> some View {
        let count = batch?.files.count ?? 0
        return Button(action: select) {
            VStack(spacing: 4) {
                Text(verbatim: label).font(.callout.weight(.medium))
                Text(bytes(batch?.total ?? 0)).font(.headline).monospacedDigit()
                Text("\(count.formatted()) \(count == 1 ? "file" : "files")").font(.caption)
                    .foregroundStyle(active ? Color.white : .secondary)
            }
            .lineLimit(1).minimumScaleFactor(0.8)
            .frame(maxWidth: .infinity).padding(.vertical, 10)
            .foregroundStyle(active ? Color.white : .primary)
            .background(active ? Color.action : Color.surface,
                        in: RoundedRectangle(cornerRadius: 10))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(active ? .isSelected : [])
    }
}
