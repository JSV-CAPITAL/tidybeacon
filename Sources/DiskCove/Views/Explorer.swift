import SwiftUI
import CoveCore

private enum ExplorerMode: String { case map, folders, files, changes }

struct Explorer: View {
    let report: Report
    let root: URL
    let ignored: IgnoreList
    @State private var trail: [URL] = []
    @SceneStorage("explorerMode") private var mode = ExplorerMode.map
    private var folder: URL { trail.last ?? root }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            ReportLine(report: report)
            HStack(spacing: 10) {
                Button { _ = trail.popLast() } label: { Image(systemName: "chevron.left") }
                    .keyboardShortcut("[", modifiers: .command)
                    .disabled(trail.isEmpty || mode == .changes).accessibilityLabel("Back to parent folder")
                if !trail.isEmpty && mode != .changes {
                    Button(root.lastPathComponent) { trail.removeAll() }
                        .buttonStyle(.link).lineLimit(1).truncationMode(.middle)
                        .accessibilityLabel("Back to \(root.lastPathComponent)").help(root.path)
                    if trail.count > 1 {
                        Menu {
                            ForEach(trail.dropLast(), id: \.self) { ancestor in
                                Button(ancestor.lastPathComponent) {
                                    trail = Array(trail.prefix { $0 != ancestor }) + [ancestor]
                                }
                            }
                        } label: { Image(systemName: "ellipsis") }
                        .fixedSize().accessibilityLabel("Enclosing folders")
                    }
                    Image(systemName: "chevron.right").font(.caption).foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                }
                let current = mode == .changes ? root : folder
                Text(current.lastPathComponent).font(.headline).lineLimit(1).truncationMode(.middle)
                    .help(current.path)
                Spacer()
                Picker("Show", selection: $mode) {
                    Text("Map").tag(ExplorerMode.map)
                    Text("By folder").tag(ExplorerMode.folders)
                    Text("Largest files").tag(ExplorerMode.files)
                    Text("What Grew?").tag(ExplorerMode.changes)
                }.labelsHidden().pickerStyle(.segmented).fixedSize()
            }
            if mode == .changes {
                StorageChanges(comparison: StorageComparison(report: report, ignored: ignored), date: report.date) {
                    trail = [$0]
                    mode = .folders
                }
            } else {
                Breakdown(files: report.files, folder: folder, mode: $mode) { trail.append($0) }
                    .id(folder).id(mode == .files)
            }
        }
    }
}

private struct Breakdown: View {
    let files: [FileItem]
    let folder: URL
    @Binding var mode: ExplorerMode
    private var largest: Bool { mode == .files }
    let enter: (URL) -> Void
    @State private var entries: [SpaceEntry]?
    @State private var map = SpaceMap([])
    private let colors: [Color] = [.ocean, .teal, .purple, .orange, .pink, .indigo]

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let entries {
                if entries.isEmpty {
                    ContentUnavailableView("No files to show", systemImage: "folder",
                                           description: Text("No eligible files were found in this folder."))
                } else if mode == .map && map.total > 0 {
                    FolderMap(entries: entries, map: map, enter: enter, showList: { mode = .folders })
                } else {
                    Text("\(bytes(map.total)) on disk").font(.title2.bold())
                    if map.total == 0 {
                        Text("These files have no allocated blocks to show on the map.")
                            .font(.callout).foregroundStyle(.secondary)
                    } else {
                        bar(entries)
                    }
                    ScrollView {
                        LazyVStack(spacing: 0) {
                            ForEach(entries.indices, id: \.self) { i in
                                row(entries[i], color: i < colors.count ? colors[i] : .gray)
                                if i + 1 < entries.count { Divider() }
                            }
                        }
                    }
                }
            } else {
                ProgressView("Calculating sizes…").frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .padding(18).panel()
        .task {
            let rows = await SpaceEntry.summarize(files, in: folder, largest: largest)
            guard !Task.isCancelled else { return }
            map = SpaceMap(rows)
            entries = rows
        }
    }

    private func share(_ entry: SpaceEntry) -> Double {
        map.total > 0 ? Double(entry.allocated) / Double(map.total) : 0
    }

    private func bar(_ entries: [SpaceEntry]) -> some View {
        GeometryReader { geo in
            HStack(spacing: 0) {
                ForEach(0..<min(entries.count, colors.count), id: \.self) { i in
                    colors[i].frame(width: geo.size.width * share(entries[i]))
                        .help("\(entries[i].id.lastPathComponent) · \(bytes(entries[i].allocated))")
                }
                Color.gray.help("Remaining items")
            }
            .clipShape(Capsule())
        }.frame(height: 16).accessibilityHidden(true)
    }

    private func row(_ entry: SpaceEntry, color: Color) -> some View {
        HStack(spacing: 12) {
            Button {
                if entry.folder { enter(entry.id) } else { reveal(entry.id) }
            } label: {
                HStack(spacing: 12) {
                    Image(systemName: entry.folder ? "folder.fill" : "doc.fill")
                        .font(.title2).foregroundStyle(color).frame(width: 24)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(entry.id.lastPathComponent).font(.body.weight(.medium))
                        if entry.folder {
                            Text(entry.count == 1 ? "1 file" : "\(entry.count.formatted()) files")
                                .font(.caption).foregroundStyle(.secondary)
                        } else if largest {
                            Text(shortPath(entry.id.deletingLastPathComponent())).font(.caption).foregroundStyle(.secondary)
                        }
                    }.lineLimit(1).truncationMode(.middle)
                    if entry.folder { Image(systemName: "chevron.right").font(.caption).foregroundStyle(.secondary) }
                    Spacer()
                    Text(share(entry), format: .percent.precision(.fractionLength(1))).foregroundStyle(.secondary)
                    Text(bytes(entry.allocated)).fontWeight(.medium).frame(width: 95, alignment: .trailing)
                }.monospacedDigit().frame(height: 52).contentShape(Rectangle())
            }.buttonStyle(.plain).help(entry.id.path)
            Button { reveal(entry.id) } label: { Image(systemName: "magnifyingglass") }
                .buttonStyle(.borderless).accessibilityLabel("Reveal \(entry.id.lastPathComponent) in Finder")
                .help("Reveal in Finder")
        }.padding(.trailing, 8)
    }
}
