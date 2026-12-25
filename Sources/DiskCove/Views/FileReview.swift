import SwiftUI
import QuickLook
import CoveCore

struct FileReview: View {
    private struct FilterKey: Equatable {
        let query: FileQuery
        let ignored: Int
    }

    let workspace: Workspace
    let report: Report
    @State private var query: FileQuery
    @State private var category = Downloads.Category.all
    @State private var groups: [Downloads.Category: FileQuery.Batch]?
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
        VStack(alignment: .leading, spacing: 14) {
            ReportLine(report: report)
            HStack(spacing: 12) {
                Picker("Show", selection: $query.filter) {
                    ForEach(FileQuery.Filter.allCases, id: \.self) { Text($0.rawValue) }
                }.frame(width: 188)
                Picker("Sort by", selection: $query.order) {
                    ForEach(FileQuery.Order.allCases, id: \.self) { Text($0.rawValue) }
                }.labelsHidden().frame(width: 130)
                Spacer()
                TextField("Search file or path", text: $query.search).textFieldStyle(.roundedBorder)
                    .frame(maxWidth: 210)
            }
            if let groups {
                let matches = groups[category]?.files ?? []
                if page == .downloads { types(groups) }
                HStack {
                    Text("\(matches.count.formatted()) \(matches.count == 1 ? "file" : "files") · \(bytes(groups[category]?.total ?? 0))").font(.headline)
                    Spacer()
                    Text(query.filter == .candidates ? "At least 100 MB or last modified ≥ 90 days ago" : "Last modified · Size on disk")
                        .font(.callout).foregroundStyle(.secondary)
                }
                if matches.isEmpty {
                    ContentUnavailableView {
                        Label("No matching files", systemImage: "doc.text.magnifyingglass")
                    } description: {
                        Text(report.files.isEmpty ? "No eligible files in this folder." : "Try a different filter or search.")
                    } actions: {
                        if !report.files.isEmpty {
                            Button("Show all files") { query.search = ""; query.filter = .all; category = .all }
                        }
                    }
                } else {
                    ScrollView {
                        LazyVStack(spacing: 0) {
                            ForEach(matches) { file in
                                HStack(spacing: 10) {
                                    Toggle("Select \(file.url.lastPathComponent)", isOn: Binding(get: {
                                        workspace.picks[page]?[file.url] != nil
                                    }, set: { selected in
                                        workspace.picks[page, default: [:]][file.url] = selected ? file.allocated : nil
                                    })).toggleStyle(.checkbox).labelsHidden()
                                    Image(nsImage: NSWorkspace.shared.icon(forFile: file.url.path))
                                        .resizable().frame(width: 28, height: 28).accessibilityHidden(true)
                                    FileLine(file: file, workspace: workspace)
                                    Button {
                                        guard file.isCurrent() else {
                                            workspace.error = "This file changed or is no longer accessible. Scan again."
                                            return
                                        }
                                        preview = file.url
                                    } label: { Image(systemName: "eye").frame(width: 20, height: 22) }
                                        .buttonStyle(.borderless).help("Quick Look")
                                        .accessibilityLabel("Preview \(file.url.lastPathComponent)")
                                    RevealButton(url: file.url)
                                }.padding(.horizontal, 14).frame(height: 58)
                                Divider().padding(.leading, 52)
                            }
                        }
                    }.panel(12).clipShape(RoundedRectangle(cornerRadius: 12))
                }
            } else {
                ProgressView("Filtering files…").frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            ReviewFooter(workspace: workspace, report: report,
                         detail: page == .downloads
                            ? "Includes selections hidden by filters. Keep unique copies and eject disk images first."
                            : "Filtered selections count too. Moving synced files can affect other devices.")
        }
        .quickLookPreview($preview)
        .task(id: FilterKey(query: query, ignored: report.ignored)) {
            let filter = query
            if !filter.search.isEmpty {
                do { try await Task.sleep(for: .milliseconds(160)) } catch { return }
            }
            groups = nil
            let results = await filter.grouped(in: report)
            guard !Task.isCancelled else { return }
            groups = results
        }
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
