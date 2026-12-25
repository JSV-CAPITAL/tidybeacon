import SwiftUI
import CoveCore

struct Explorer: View {
    let report: Report
    let root: URL
    let ignored: IgnoreList
    private enum Mode: String { case folders, files, changes }
    @State private var trail: [URL] = []
    @SceneStorage("explorerMode") private var mode = Mode.folders
    private var folder: URL { trail.last ?? root }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            ReportLine(report: report)
            HStack(spacing: 10) {
                Button { _ = trail.popLast() } label: { Image(systemName: "chevron.left") }
                    .keyboardShortcut("[", modifiers: .command)
                    .disabled(trail.isEmpty || mode == .changes).accessibilityLabel("Back to parent folder")
                Text(mode == .changes ? root.lastPathComponent : trail.isEmpty ? "All scanned items" : shortPath(folder))
                    .font(.headline).lineLimit(1).truncationMode(.middle)
                    .help(mode == .changes ? root.path : folder.path)
                Spacer()
                Picker("Show", selection: $mode) {
                    Text("By folder").tag(Mode.folders)
                    Text("Largest files").tag(Mode.files)
                    Text("What Grew?").tag(Mode.changes)
                }.labelsHidden().pickerStyle(.segmented).fixedSize()
            }
            if mode == .changes {
                StorageChanges(comparison: StorageComparison(report: report, ignored: ignored), date: report.date) {
                    trail = [$0]
                    mode = .folders
                }
            } else {
                Breakdown(files: report.files, folder: folder, largest: mode == .files) { trail.append($0) }
                    .id(folder).id(mode)
            }
        }
    }
}

private struct Breakdown: View {
    let files: [FileItem]
    let folder: URL
    let largest: Bool
    let enter: (URL) -> Void
    @State private var entries: [SpaceEntry]?
    @State private var total: Int64 = 0
    private let colors: [Color] = [.ocean, .teal, .purple, .orange, .pink, .indigo]

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let entries {
                if entries.isEmpty {
                    ContentUnavailableView("No files to show", systemImage: "folder",
                                           description: Text("No eligible files were found in this folder."))
                } else {
                    Text("\(bytes(total)) on disk").font(.title2.bold())
                    bar(entries)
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
            total = rows.reduce(0) { $0 + $1.allocated }
            entries = rows
        }
    }

    private func share(_ entry: SpaceEntry) -> Double {
        total > 0 ? Double(entry.allocated) / Double(total) : 0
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
