import SwiftUI
import QuickLook
import CoveCore

struct ExplorerFolderSheet: View {
    let workspace: Workspace
    let inventory: SpaceInventory
    let folder: URL
    @Environment(\.dismiss) private var dismiss
    @State private var adding = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Review folder").font(.title2.bold())
                Spacer()
                Button("Cancel") { adding = false; dismiss() }.keyboardShortcut(.cancelAction)
            }
            Text(shortPath(folder)).lineLimit(1).truncationMode(.middle).help(folder.path)
            Text("Includes eligible documents and media in subfolders. Hidden items, protected locations, archives and installers stay out. Folders never move.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Inspection(title: "Checking eligible files…", load: { [inventory, folder] in
                try inventory.reviewFolder(folder)
            }) { review in
                FolderFiles(workspace: workspace, review: review, adding: $adding)
            }
        }
        .padding(22).frame(width: 720, height: 580).interactiveDismissDisabled(adding)
    }
}

private struct FolderFiles: View {
    let workspace: Workspace
    let review: ExplorerFolderReview
    @Binding var adding: Bool
    @Environment(\.dismiss) private var dismiss
    @State private var query: FileQuery = {
        var query = FileQuery()
        query.filter = .all
        query.filter.requireBoth = true
        return query
    }()
    @State private var category = Downloads.Category.all
    @State private var result: (query: FileQuery, groups: [Downloads.Category: FileQuery.Batch])?
    @State private var page = 0
    @State private var chosen = Set<URL>()
    @State private var preview: URL?
    @State private var failure: String?
    @State private var confirmHidden = false
    @State private var coverage = false
    private var prior: ExplorerSelection { workspace.explorerSelection }

    var body: some View {
        let report = review.report
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("\(report.files.count.formatted()) eligible · \(bytes(review.bytes)) on disk")
                Spacer()
                Button("\(report.excluded) excluded · \(report.ignored) ignored · \(report.skipped) skipped") {
                    coverage.toggle()
                }.popover(isPresented: $coverage) { details }
            }.font(.callout).monospacedDigit()
            if review.limited || report.skipped > 0 {
                Label(review.limited ? "Partial review at 50,000 entries. Choose a smaller folder for more detail."
                      : "Some locations could not be checked. Totals cover only the files shown here.",
                      systemImage: "exclamationmark.triangle").foregroundStyle(.orange).font(.callout)
            }
            filters
            if let result, result.query == query {
                files(result.groups[category])
            } else {
                ProgressView("Filtering files…").frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            if let failure { Text(failure).font(.callout).foregroundStyle(.orange) }
        }
        .disabled(adding || workspace.locked)
        .quickLookPreview($preview)
        .task(id: query) { [query] in
            let groups = await query.grouped(in: report)
            guard !Task.isCancelled else { return }
            page = 0
            result = (query, groups)
        }
        .task(id: adding) {
            guard adding else { return }
            defer { adding = false }
            do {
                let updated = try await review.adding(chosen, to: prior, using: workspace.scanner)
                guard adding, !Task.isCancelled, !workspace.locked else { return }
                workspace.explorerSelection = updated
                dismiss()
            } catch { failure = error.localizedDescription }
        }
    }

    private var details: some View {
        let report = review.report
        return VStack(alignment: .leading, spacing: 8) {
            Text("Folder coverage").font(.headline)
            Text("\(report.excluded) protected or unsupported · Includes links, ineligible types and excluded folders.")
            Text("\(report.ignored) ignored · Items on your Ignore List.")
            Text("\(report.accessDenied) denied · macOS refused access.")
            Text("\(report.skipped - report.accessDenied) other failures · Couldn’t read a file or folder.")
            Text("Hidden entries and contents of excluded folders aren’t counted.").foregroundStyle(.secondary)
            if !report.issues.isEmpty {
                Text("Examples").fontWeight(.medium)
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
        let hidden = chosen.subtracting(visible).count
        let overLimit = prior.count + chosen.count > max(1, workspace.remainingCapacity)
        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("\(matches.count.formatted()) matches · \(bytes(batch?.total ?? 0))")
                Spacer()
                Button("Select Page") { chosen.formUnion(visible) }.disabled(visible.isSubset(of: chosen))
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
                Button("Clear New") { chosen.removeAll() }.disabled(chosen.isEmpty)
                Button(adding ? "Checking…" : "Add \(chosen.count) to Selection") {
                    if hidden > 0 { confirmHidden = true } else { adding = true }
                }.disabled(chosen.isEmpty || overLimit).buttonStyle(.borderedProminent)
            }
        }
        .alert("Include \(hidden) choices outside this page?", isPresented: $confirmHidden) {
            Button("Add All \(chosen.count)") { adding = true }
            Button("Keep Current Page Only") { chosen.formIntersection(visible) }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This adds files to your Explorer selection for review. Nothing moves yet.")
        }
    }

    private func row(_ file: FileItem) -> some View {
        let saved = prior.contains(file.url)
        return HStack(spacing: 10) {
            Toggle(isOn: Binding(get: { saved || chosen.contains(file.url) }, set: { enabled in
                if enabled { chosen.insert(file.url) } else { chosen.remove(file.url) }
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
