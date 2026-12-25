import SwiftUI
import CoveCore

struct FileReview: View {
    let workspace: Workspace
    let report: Report
    @State private var query = FileQuery()
    @State private var matches: [FileItem]?
    @State private var total: Int64 = 0

    var body: some View {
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
            if let matches {
                HStack {
                    Text("\(matches.count.formatted()) \(matches.count == 1 ? "file" : "files") · \(bytes(total))").font(.headline)
                    Spacer()
                    Text(query.filter == .candidates ? "At least 100 MB or last modified ≥ 90 days ago" : "Last modified · Size on disk")
                        .font(.callout).foregroundStyle(.secondary)
                }
                if matches.isEmpty {
                    ContentUnavailableView {
                        Label("No matching files", systemImage: "doc.text.magnifyingglass")
                    } description: {
                        Text(report.files.isEmpty ? "No eligible files in this folder." : "Try a different size, date or search.")
                    } actions: {
                        if !report.files.isEmpty {
                            Button("Show all files") { query.search = ""; query.filter = .all }
                        }
                    }
                } else {
                    ScrollView {
                        LazyVStack(spacing: 0) {
                            ForEach(matches) { file in
                                HStack(spacing: 10) {
                                    Toggle("Select \(file.url.lastPathComponent)", isOn: Binding(get: {
                                        workspace.picks[.files]?[file.url] != nil
                                    }, set: { selected in
                                        workspace.picks[.files, default: [:]][file.url] = selected ? file.allocated : nil
                                    })).toggleStyle(.checkbox).labelsHidden()
                                    Image(nsImage: NSWorkspace.shared.icon(forFile: file.url.path))
                                        .resizable().frame(width: 28, height: 28).accessibilityHidden(true)
                                    FileLine(file: file)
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
                         detail: "Filtered selections count too. Moving synced files can affect other devices.")
        }
        .task(id: query) {
            let filter = query
            if !filter.search.isEmpty {
                do { try await Task.sleep(for: .milliseconds(160)) } catch { return }
            }
            matches = nil
            let results = await filter.results(in: report)
            guard !Task.isCancelled else { return }
            total = results.reduce(0) { $0 + $1.allocated }
            matches = results
        }
    }
}
