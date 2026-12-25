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
                Text("Similar images can differ in detail, quality or edits. Click an image to compare before choosing what to move to Trash.")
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
            PhotoComparison(group: item.group, focus: item.index)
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
                            Toggle(file.url.lastPathComponent, isOn: Binding(get: { selected }, set: { on in
                                workspace.picks[.similar, default: [:]][file.url] = on ? file.allocated : nil
                            })).toggleStyle(.checkbox).disabled(keep).lineLimit(1).truncationMode(.middle)
                            Spacer(minLength: 0)
                            if keep { Image(systemName: "lock.fill").foregroundStyle(.secondary).accessibilityLabel("Keep") }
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

private struct PhotoComparison: View {
    let group: CoveCore.Group
    @State var focus: Int
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let file = group.files[focus]
        VStack(spacing: 12) {
            HStack {
                Text(file.url.lastPathComponent).font(.headline).lineLimit(1).truncationMode(.middle)
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            PhotoPreview(file: file, large: true).id(file.id)
            HStack {
                Text(shortPath(file.url)).lineLimit(1).truncationMode(.middle).help(file.url.path)
                RevealButton(url: file.url)
                Spacer()
                Button { focus = max(0, focus - 1) } label: { Image(systemName: "chevron.left") }
                    .disabled(focus == 0).keyboardShortcut(.leftArrow, modifiers: []).accessibilityLabel("Previous image")
                Text("\(focus + 1) of \(group.files.count)").monospacedDigit().fixedSize()
                Button { focus = min(group.files.count - 1, focus + 1) } label: { Image(systemName: "chevron.right") }
                    .disabled(focus == group.files.count - 1).keyboardShortcut(.rightArrow, modifiers: []).accessibilityLabel("Next image")
            }
        }.padding(20).frame(width: 640)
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
            }.frame(height: large ? 370 : 136).clipShape(RoundedRectangle(cornerRadius: 7))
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
