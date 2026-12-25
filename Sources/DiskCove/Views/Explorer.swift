import SwiftUI
import CoveCore

struct Explorer: View {
    let report: Report
    let root: URL
    @State private var trail: [URL] = []
    @State private var largest = false
    private var folder: URL { trail.last ?? root }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            ReportLine(report: report)
            HStack(spacing: 10) {
                Button { _ = trail.popLast() } label: { Image(systemName: "chevron.left") }
                    .keyboardShortcut("[", modifiers: .command)
                    .disabled(trail.isEmpty).accessibilityLabel("Back to parent folder")
                Text(trail.isEmpty ? "All scanned items" : shortPath(folder))
                    .font(.headline).lineLimit(1).truncationMode(.middle)
                    .help(folder.path)
                Spacer()
                Picker("Show", selection: $largest) {
                    Text("By folder").tag(false)
                    Text("Largest files").tag(true)
                }.labelsHidden().pickerStyle(.segmented).fixedSize()
            }
            Breakdown(files: report.files, folder: folder, largest: largest) { trail.append($0) }
                .id(folder).id(largest)
        }
    }
}

private struct Entry: Identifiable, Sendable {
    let id: URL
    let folder: Bool
    var allocated: Int64 = 0
    var count = 0

    static func summarize(_ files: [FileItem], in folder: URL, largest: Bool) async -> [Entry] {
        let prefix = folder.pathComponents
        var folders: [String: Entry] = [:]
        var rows: [Entry] = []
        for file in files {
            if Task.isCancelled { return [] }
            let parts = file.url.pathComponents
            guard parts.count > prefix.count, parts.starts(with: prefix) else { continue }
            if largest || parts.count == prefix.count + 1 {
                rows.append(Entry(id: file.url, folder: false, allocated: file.allocated, count: 1))
            } else {
                let name = parts[prefix.count]
                if folders[name] == nil {
                    folders[name] = Entry(id: folder.appending(path: name, directoryHint: .isDirectory), folder: true)
                }
                folders[name]?.allocated += file.allocated
                folders[name]?.count += 1
            }
        }
        if !largest {
            rows += folders.values
            rows.sort { $0.allocated > $1.allocated }
        }
        return rows
    }
}

private struct Breakdown: View {
    let files: [FileItem]
    let folder: URL
    let largest: Bool
    let enter: (URL) -> Void
    @State private var entries: [Entry]?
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
            let rows = await Entry.summarize(files, in: folder, largest: largest)
            guard !Task.isCancelled else { return }
            total = rows.reduce(0) { $0 + $1.allocated }
            entries = rows
        }
    }

    private func share(_ entry: Entry) -> Double {
        total > 0 ? Double(entry.allocated) / Double(total) : 0
    }

    private func bar(_ entries: [Entry]) -> some View {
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

    private func row(_ entry: Entry, color: Color) -> some View {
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
