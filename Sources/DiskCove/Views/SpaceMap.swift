import SwiftUI
import CoveCore

struct FolderMap: View {
    let workspace: Workspace
    let report: SpaceInventory
    let entries: [SpaceEntry]
    let map: SpaceMap
    let enter: (URL) -> Void
    let preview: (SpaceEntry) -> Void
    let showList: () -> Void
    @State private var hover: SpaceMap.Tile?
    private let colors: [Color] = [
        Color(red: 0.08, green: 0.34, blue: 0.72), Color(red: 0.02, green: 0.43, blue: 0.44),
        Color(red: 0.39, green: 0.28, blue: 0.68), Color(red: 0.66, green: 0.27, blue: 0.16),
        Color(red: 0.58, green: 0.19, blue: 0.38), Color(red: 0.18, green: 0.41, blue: 0.26)
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("\(bytes(map.total)) on disk").font(.title2.bold())
                Spacer()
                Button(entries.count == 1 ? "List 1 item" : "List all \(entries.count.formatted()) items", action: showList)
            }
            GeometryReader { geo in
                ForEach(map.tiles(in: geo.size)) { tile in
                    cell(tile)
                }
            }
            if let hover {
                HStack {
                    Text(name(hover)).lineLimit(1).truncationMode(.middle)
                    Spacer()
                    Text(detail(hover)).monospacedDigit()
                }.font(.callout.weight(.medium))
            } else {
                Text("Click a folder to explore or a file to preview or reveal it. Use List for small tiles.")
                    .font(.callout).foregroundStyle(.secondary)
            }
        }
    }

    private func name(_ tile: SpaceMap.Tile) -> String {
        tile.count > 1 ? "\(tile.count.formatted()) more items" : entries[tile.id].id.lastPathComponent
    }

    private func detail(_ tile: SpaceMap.Tile) -> String {
        let share = Double(tile.allocated) / Double(map.total)
        return "\(bytes(tile.allocated)) · \(share.formatted(.percent.precision(.fractionLength(1))))"
    }

    private func cell(_ tile: SpaceMap.Tile) -> some View {
        let entry = entries[tile.id]
        let other = tile.count > 1
        let icon = other ? "list.bullet" : entry.folder ? "folder.fill" : "doc.fill"
        let frame = tile.frame
        let large = frame.width >= 150 && frame.height >= 95
        let selectable = !entry.folder && !other && frame.width >= 80 && frame.height >= 34
        let selected = !other && workspace.explorerSelection.contains(entry.id)
        let tint = other ? Color(red: 0.27, green: 0.32, blue: 0.39) : colors[tile.id % colors.count]
        return Button {
            if other { showList() }
            else if entry.folder { enter(entry.id) }
            else if entry.canPreview { preview(entry) }
            else { reveal(entry.id) }
        } label: {
            VStack(alignment: .leading, spacing: 5) {
                if large {
                    Image(systemName: icon).font(.title3).padding(.bottom, 2)
                }
                if frame.width >= 64 && frame.height >= 28 {
                    Text(name(tile)).font(large ? .headline : .callout.weight(.semibold))
                        .lineLimit(1).truncationMode(.middle)
                        .padding(.trailing, selectable && !large ? 26 : 0)
                    if frame.height >= 52 {
                        Text(large ? detail(tile) : bytes(tile.allocated)).font(.callout)
                            .lineLimit(1).minimumScaleFactor(0.82).monospacedDigit()
                    }
                } else if min(frame.width, frame.height) >= 23 {
                    Image(systemName: icon).font(.caption)
                }
            }
            .foregroundStyle(.white).padding(large ? 13 : 5)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(tint.gradient, in: RoundedRectangle(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8)
                .strokeBorder(.white.opacity(selected ? 1 : hover?.id == tile.id ? 0.7 : 0), lineWidth: selected ? 3 : 2))
            .padding(2).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .frame(width: frame.width, height: frame.height).clipped()
        .contentShape(Rectangle())
        .onHover { inside in
            if inside { hover = tile }
            else if hover?.id == tile.id { hover = nil }
        }
        .help(other ? "List all items" : entry.id.path)
        .accessibilityLabel("\(name(tile)), \(detail(tile))")
        .accessibilityHint(other ? "List all items" : entry.folder ? "Explore folder" : entry.canPreview ? "Quick Look" : "Reveal file in Finder")
        .overlay(alignment: .topTrailing) {
            if selectable {
                ExplorerPick(workspace: workspace, inventory: report, entry: entry, tile: true).padding(5)
            }
        }
        .position(x: frame.midX, y: frame.midY)
    }
}
