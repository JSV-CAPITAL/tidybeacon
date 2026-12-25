import SwiftUI
import CoveCore

struct SimilarReview: View {
    let workspace: Workspace
    let report: Report
    private struct Preview: Identifiable {
        let group: CoveCore.Group
        let index: Int
        var id: URL { group.files[index].url }
    }
    @State private var preview: Preview?

    var body: some View {
        VStack(alignment: .leading, spacing: 15) {
            ReportLine(report: report)
            if report.groups.isEmpty {
                ContentUnavailableView("No similar images found", systemImage: "photo.on.rectangle",
                    description: Text(report.skipped == 0 ? "Try a different folder of photos." : "Open scan details to check skipped files."))
            } else {
                Text("Click an image to compare versions side by side. Check for differences in detail, quality and edits before selecting files for Trash.")
                    .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 22) {
                        ForEach(report.groups.indices, id: \.self) { index in
                            gallery(report.groups[index], number: index + 1)
                        }
                    }.padding(2)
                }
                ReviewFooter(workspace: workspace, report: report, detail: "At least one image in each group must stay.")
            }
        }
        .sheet(item: $preview) { item in
            PhotoComparison(workspace: workspace, group: item.group, left: item.index, right: item.index == 0 ? 1 : 0)
        }
    }

    private func gallery(_ group: CoveCore.Group, number: Int) -> some View {
        let picks = workspace.picks[.similar] ?? [:]
        let picked = group.files.reduce(0) { $0 + (picks[$1.url] == nil ? 0 : 1) }
        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Group \(number)").font(.headline)
                Text("·  \(group.files.count) images").foregroundStyle(.secondary)
                Spacer()
                if picked > 0 { Text("\(picked) selected").foregroundStyle(Color.ocean) }
            }
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 190, maximum: 320), spacing: 12)], alignment: .leading, spacing: 12) {
                ForEach(group.files.indices, id: \.self) { index in
                    let file = group.files[index]
                    let selected = picks[file.url] != nil
                    let keep = !selected && picked == group.files.count - 1
                    VStack(spacing: 7) {
                        Button {
                            preview = Preview(group: group, index: index)
                        } label: {
                            PhotoPreview(file: file, large: false)
                        }.buttonStyle(.plain).accessibilityLabel("Compare \(file.url.lastPathComponent)")
                        HStack(spacing: 5) {
                            PhotoChoice(workspace: workspace, file: file, keep: keep, label: file.url.lastPathComponent)
                            Spacer(minLength: 0)
                            IgnoreButton(workspace: workspace, url: file.url)
                            RevealButton(url: file.url)
                        }
                    }
                    .padding(10).panel(12)
                    .overlay(RoundedRectangle(cornerRadius: 12).stroke(selected ? Color.ocean : .clear, lineWidth: 2))
                    .help(file.url.path)
                }
            }
        }
    }
}

private struct PhotoChoice: View {
    let workspace: Workspace
    let file: FileItem
    let keep: Bool
    let label: String

    var body: some View {
        Toggle(label, isOn: Binding(
            get: { workspace.picks[.similar]?[file.url] != nil },
            set: { workspace.picks[.similar, default: [:]][file.url] = $0 ? file.allocated : nil }
        ))
        .toggleStyle(.checkbox).disabled(keep).lineLimit(1).truncationMode(.middle)
        .accessibilityLabel("Select \(shortPath(file.url)) for Trash")
        if keep {
            Image(systemName: "lock.fill").foregroundStyle(.secondary)
                .accessibilityLabel("Keep").help("At least one image in this group must stay.")
        }
    }
}

private struct PhotoComparison: View {
    let workspace: Workspace
    let group: CoveCore.Group
    @State var left: Int
    @State var right: Int
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let picks = workspace.picks[.similar] ?? [:]
        let selected = group.files.filter { picks[$0.url] != nil }
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("Compare images").font(.title2.bold())
                Text("\(selected.count) of \(group.files.count) selected · \(bytes(selected.reduce(0) { $0 + $1.allocated }))")
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            HStack(alignment: .top, spacing: 16) {
                pane($left, excluding: right, isLeft: true, selected: selected.count)
                pane($right, excluding: left, isLeft: false, selected: selected.count)
            }
            Text("Leave at least one image in the group. Choose Done to review your selections before moving anything.")
                .foregroundStyle(.secondary).font(.callout)
        }.padding(20).frame(width: 860)
    }

    private func pane(_ index: Binding<Int>, excluding other: Int, isLeft: Bool, selected: Int) -> some View {
        let current = index.wrappedValue
        let file = group.files[current]
        let side = isLeft ? "left" : "right"
        let picked = workspace.picks[.similar]?[file.url] != nil
        let keep = !picked && selected == group.files.count - 1
        return VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 8) {
                Text(file.url.lastPathComponent).font(.headline).lineLimit(1).truncationMode(.middle)
                Spacer()
                if group.files.count > 2 {
                    let previous = group.files.indices[..<current].last { $0 != other }
                    let next = group.files.indices[(current + 1)...].first { $0 != other }
                    Button { if let previous { index.wrappedValue = previous } } label: { Image(systemName: "chevron.left") }
                        .disabled(previous == nil).keyboardShortcut(.leftArrow, modifiers: isLeft ? .option : [])
                        .accessibilityLabel("Previous image on the \(side)")
                    Text("\(current + 1) of \(group.files.count)").monospacedDigit().fixedSize()
                    Button { if let next { index.wrappedValue = next } } label: { Image(systemName: "chevron.right") }
                        .disabled(next == nil).keyboardShortcut(.rightArrow, modifiers: isLeft ? .option : [])
                        .accessibilityLabel("Next image on the \(side)")
                }
            }
            PhotoPreview(file: file, large: true).id(file.id)
            Text("Modified \(file.modified.formatted(date: .abbreviated, time: .shortened))")
                .font(.callout).foregroundStyle(.secondary)
            Text(shortPath(file.url)).textSelection(.enabled).lineLimit(1).truncationMode(.middle)
                .help(file.url.path)
            Divider()
            HStack {
                PhotoChoice(workspace: workspace, file: file, keep: keep, label: "Select for Trash")
                if keep { Text("Keep").foregroundStyle(.secondary) }
                Spacer()
                RevealButton(url: file.url)
            }
        }
        .frame(maxWidth: .infinity).padding(12).panel(12)
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(picked ? Color.ocean : .clear, lineWidth: 2))
    }
}

private struct PhotoPreview: View {
    let file: FileItem
    let large: Bool
    @State private var picture: PhotoLoader.Preview?
    @State private var failed = false

    var body: some View {
        VStack(spacing: 7) {
            ZStack {
                RoundedRectangle(cornerRadius: 7).fill(.primary.opacity(0.045))
                if let picture {
                    Image(decorative: picture.image, scale: 1).resizable().scaledToFit()
                } else if failed {
                    Label("Preview unavailable", systemImage: "photo")
                } else {
                    ProgressView().controlSize(.small)
                }
            }.frame(height: large ? 300 : 136).clipShape(RoundedRectangle(cornerRadius: 7))
            HStack {
                if let picture { Text("\(picture.width) × \(picture.height)") }
                Spacer()
                Text(bytes(file.allocated))
            }.font(.callout).foregroundStyle(.secondary)
        }
        .task {
            let image = await PhotoLoader.shared.load(file, size: large ? 1536 : 560)
            guard !Task.isCancelled else { return }
            picture = image
            failed = image == nil
        }
        .onDisappear { picture = nil }
    }
}

// Decode one source at a time to bound peak memory while scrolling.
private actor PhotoLoader {
    static let shared = PhotoLoader()
    typealias Preview = (image: CGImage, width: Int, height: Int)

    func load(_ file: FileItem, size: Int) -> Preview? {
        guard !Task.isCancelled else { return nil }
        return autoreleasepool { SimilarImages.preview(file, maxPixelSize: size) }
    }
}
