import SwiftUI
import CoveCore

struct SimilarReview: View {
    let workspace: Workspace
    let report: Report

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            ReportLine(report: report)
            if report.groups.isEmpty {
                if report.duplicateIndex != nil, workspace.picks[.similar]?.isEmpty == false {
                    ReviewFooter(workspace: workspace, report: report, detail: "All marked images are outside this page.")
                }
                ContentUnavailableView(report.duplicateIndex == nil ? "No similar images found" : "No groups match this review", systemImage: "photo.on.rectangle",
                    description: Text(report.skipped == 0 ? "Try a different folder of photos." : "Open scan details to check skipped files."))
            } else {
                PhotoGallery(workspace: workspace, groups: report.photoGroups, library: false)
                ReviewFooter(workspace: workspace, report: report, detail: "At least one image in each group must stay.")
            }
        }
    }
}

extension Workspace {
    fileprivate func picked(_ photo: PhotoCandidate) -> Bool {
        switch photo.id {
        case .file(let url): picks[.similar]?[url] != nil
        case .asset(let id): libraryPicks.contains(id)
        }
    }

    fileprivate func select(_ photo: PhotoCandidate, _ on: Bool) {
        guard photo.protection == nil else { return }
        switch photo.id {
        case .file(let url):
            if on, let report = reports[.similar], report.duplicateIndex != nil {
                guard (picks[.similar]?.count ?? 0) < DuplicateDraft.limit,
                      !report.groups.contains(where: { $0.splitKeeper == url }) else { return }
            }
            picks[.similar, default: [:]][url] = on ? photo.size : nil
        case .asset(let id):
            if on {
                guard let page = libraryScan?.page, libraryPicks.count < PhotoPage.selectionLimit,
                      page.matches.contains(id), page.originals.checked(id),
                      !page.originals.mustKeep(id, selected: libraryPicks),
                      let group = page.groups.first(where: { $0.contains(where: { $0.id == photo.id }) }),
                      group.contains(where: { $0.id != photo.id && !picked($0) }) else { return }
                libraryPicks.insert(id)
            } else { libraryPicks.remove(id) }
        }
    }
}

struct PhotoGallery: View {
    let workspace: Workspace
    let groups: [[PhotoCandidate]]
    let library: Bool
    @State private var preference = PhotoPreference.balanced
    @State private var confidence: SimilarImages.Confidence?
    @State private var screenshotsOnly = false
    @State private var preview: Preview?
    private struct Preview: Identifiable {
        let group: [PhotoCandidate]
        let index: Int
        var id: PhotoCandidate.ID { group[index].id }
    }

    var body: some View {
        let visible = groups.filter { group in
            if screenshotsOnly && group.first?.quality.screenshot != true { return false }
            guard let confidence, !library else { return true }
            return group.contains { photo in
                guard let file = photo.file else { return false }
                return workspace.reports[.similar]?.imageConfidence[file.url] == confidence
            }
        }
        let picks = library ? Set(workspace.libraryPicks.map(PhotoCandidate.ID.asset))
            : Set((workspace.picks[.similar] ?? [:]).keys.map(PhotoCandidate.ID.file))
        let suggested = library ? preference.extras(in: visible, keeping: picks) : visible.flatMap { group -> [PhotoCandidate] in
            guard !group.contains(where: { picks.contains($0.id) }), let keep = keeper(group) else { return [] }
            return group.filter { $0.id != keep.id && $0.protection == nil }
        }
        let extras = eligible(suggested)
        let hidden = picks.count - visible.reduce(0) { $0 + $1.filter { picks.contains($0.id) }.count }
        HStack {
            Picker("Prefer", selection: $preference) {
                ForEach(PhotoPreference.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }.fixedSize()
            if !library { Toggle("Screenshots only", isOn: $screenshotsOnly).toggleStyle(.checkbox) }
            Spacer()
            Button("Select Extras (\(extras.count))") {
                for item in extras { workspace.select(item, true) }
            }.disabled(extras.isEmpty || workspace.locked || exceedsLimit(extras))
                .help("Select other eligible images in visible groups with no previous choices. Keep the suggested image.")
        }
        if !library {
            Picker("Groups on this page containing", selection: $confidence) {
                Text("All matches").tag(SimilarImages.Confidence?.none)
                Text("Exact").tag(SimilarImages.Confidence?.some(.exact))
                Text("Strong").tag(SimilarImages.Confidence?.some(.strong))
                Text("Possible · inspect only").tag(SimilarImages.Confidence?.some(.possible))
            }.pickerStyle(.segmented)
        }
        Text(guidance).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        if hidden > 0 {
            Label("\(hidden) selected outside this view. Review includes them.", systemImage: "eye.slash")
                .foregroundStyle(.orange).font(.callout)
        }
        if visible.isEmpty {
            ContentUnavailableView("No groups match these filters", systemImage: "rectangle.dashed")
        } else {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 22) {
                    ForEach(visible.indices, id: \.self) { index in
                        gallery(visible[index], number: index + 1)
                    }
                }.padding(2)
            }
            .sheet(item: $preview) { item in
                PhotoComparison(workspace: workspace, group: item.group, left: item.index, right: item.index == 0 ? 1 : 0)
            }
        }
    }

    private func eligible(_ suggestions: [PhotoCandidate]) -> [PhotoCandidate] {
        guard library else {
            let locked = Set(workspace.reports[.similar]?.groups.compactMap(\.splitKeeper) ?? [])
            return suggestions.filter { if case .file(let url) = $0.id { return !locked.contains(url) }; return false }
        }
        guard let page = workspace.libraryScan?.page else { return [] }
        return page.originals.safeExtras(suggestions.filter { $0.asset.map { page.matches.contains($0.id) } == true })
    }

    private func exceedsLimit(_ extras: [PhotoCandidate]) -> Bool {
        if !library && workspace.reports[.similar]?.duplicateIndex != nil {
            return extras.count + (workspace.picks[.similar]?.count ?? 0) > DuplicateDraft.limit
        }
        return library && extras.count + workspace.libraryPicks.count > PhotoPage.selectionLimit
    }

    private var guidance: String {
        switch preference {
        case .balanced: "Suggestions weigh pixel count and edge detail. Larger files break ties but may just have more metadata. Click to compare before choosing. Select Extras skips groups you’ve started."
        case .resolution: "Suggestions favor the most pixels. Enlarged images can look blurry. Check the previews for differences and edits."
        case .sharpest: "Suggestions favor stronger edges in comparable previews. Noise and text can look sharp. Check faces and fine detail."
        case .oldest, .newest: library ? "Suggestions use the creation date from Photos. Check that you keep the edits you want."
            : "Suggestions use the file’s modification date. Copying or editing a file can change its date."
        }
    }

    private func lockedKeeper(_ group: [PhotoCandidate]) -> PhotoCandidate? {
        guard !library, let first = group.first, let url = first.file?.url,
              workspace.reports[.similar]?.groups.contains(where: { $0.splitKeeper == url }) == true else { return nil }
        return first
    }

    private func keeper(_ group: [PhotoCandidate]) -> PhotoCandidate? {
        lockedKeeper(group) ?? preference.keeper(in: group.filter { $0.protection == nil })
    }

    private func keepButton(_ keep: PhotoCandidate, _ group: [PhotoCandidate], _ label: String? = nil) -> some View {
        let atLimit = workspace.reports[.similar]?.duplicateIndex != nil &&
            (workspace.picks[.similar]?.count ?? 0) + group.count - 1 > DuplicateDraft.limit
        return Button(label.map { "\($0) · \(keep.name)" } ?? "Keep this, mark others") {
            let others = eligible(group.filter { $0.id != keep.id && $0.protection == nil })
            guard !workspace.locked, !group.contains(where: { workspace.picked($0) }), !exceedsLimit(others) else { return }
            for item in others { workspace.select(item, true) }
        }.disabled(workspace.locked || atLimit)
    }

    private func gallery(_ group: [PhotoCandidate], number: Int) -> some View {
        let picked = group.filter { workspace.picked($0) }
        let suggestion = library ? preference.keeper(in: group) : keeper(group)
        let proposed = group.filter { $0.id != suggestion?.id && $0.protection == nil }
        let originals = library ? workspace.libraryScan?.page.originals : nil
        let others = eligible(proposed)
        let maximum = group.map(\.quality.detail).max() ?? 0
        let minimum = group.map(\.quality.detail).min() ?? 0
        let estimate = CleanupOutcome.total((picked.isEmpty ? others : picked).map(\.size))
        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Text(group.first?.quality.screenshot == true ? "Screenshots \(number)" : "Group \(number)").font(.headline)
                Text("·  \(group.count) images").foregroundStyle(.secondary)
                Spacer()
                if !picked.isEmpty { Text("\(picked.count) selected").foregroundStyle(Color.ocean) }
                if suggestion != nil || !picked.isEmpty {
                    if let estimate {
                        Text("\(bytes(estimate)) \(library ? "media" : "on disk")\(picked.isEmpty ? " in extras" : "")")
                            .monospacedDigit().foregroundStyle(.secondary)
                    } else if library && !others.isEmpty { Text("Size unavailable").foregroundStyle(.secondary) }
                }
                if !library, lockedKeeper(group) == nil, picked.isEmpty {
                    Menu("Keep one, mark others") {
                        ForEach([PhotoPreference.oldest, .newest], id: \.self) { choice in
                            if let file = choice.keeper(in: group) { keepButton(file, group, choice.rawValue) }
                        }
                        let ordered = group.sorted { ($0.file?.size ?? 0) < ($1.file?.size ?? 0) }
                        if let small = ordered.first { keepButton(small, group, "Smallest") }
                        if let big = ordered.last { keepButton(big, group, "Largest") }
                    }.fixedSize()
                }
                if !picked.isEmpty {
                    Button("Clear Group") { for item in picked { workspace.select(item, false) } }
                } else if suggestion != nil && !others.isEmpty {
                    Button("Select Group Extras") { for item in others { workspace.select(item, true) } }
                        .disabled(exceedsLimit(others))
                }
            }.font(.callout)
            if !library, let suggestion {
                let retained = group.filter { !workspace.picked($0) }
                if retained.count == 1, let choice = retained.first {
                    Text("Keeping \(choice.name) · \(choice.quality.width) × \(choice.quality.height)").font(.callout)
                } else if lockedKeeper(group) != nil {
                    Text("Keeping \(suggestion.name) · fixed comparison reference for this group").font(.callout)
                } else if picked.isEmpty {
                    Text("Suggested · \(suggestion.name) · \(preference.reason(suggestion))").font(.callout)
                }
            }
            if let originals {
                let spanning = group.first?.batchNumber != group.last?.batchNumber
                let potential = group.first.flatMap { workspace.libraryScan?.page.potential[$0.id] } ?? 0
                Text(originals.label(group) + (spanning ? " · Across batches" : "") +
                     (potential > 0 ? " · Up to \(bytes(potential)) of media across the group" : ""))
                    .font(.callout.weight(.medium)).foregroundStyle(.secondary)
            }
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 190, maximum: 320), spacing: 12)], alignment: .leading, spacing: 12) {
                ForEach(group.indices, id: \.self) { index in
                    let file = group[index]
                    let selected = workspace.picked(file)
                    let keep = !selected && picked.count == group.count - 1
                    VStack(spacing: 7) {
                        Button {
                            preview = Preview(group: group, index: index)
                        } label: {
                            PhotoPreview(file: file, large: false)
                        }.buttonStyle(.plain).accessibilityLabel("Compare \(file.name)")
                        if !library, picked.isEmpty, lockedKeeper(group) == nil {
                            keepButton(file, group).lineLimit(1).font(.caption)
                        }
                        if let confidence = file.confidence {
                            Text(confidence.rawValue + " vs first").font(.caption).foregroundStyle(.secondary)
                        }
                        if let asset = file.asset, let originals {
                            Text(originals.description(for: asset.id))
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        HStack(spacing: 5) {
                            PhotoChoice(workspace: workspace, file: file, keep: keep, label: file.name)
                            Spacer(minLength: 0)
                            if let local = file.file {
                                IgnoreButton(workspace: workspace, url: local.url)
                                RevealButton(url: local.url)
                            }
                        }
                        HStack {
                            if !selected && file.id == suggestion?.id {
                                Label("Suggested keep", systemImage: "checkmark.circle").foregroundStyle(Color.ocean)
                            } else if let date = file.date {
                                Text(date, style: .date).foregroundStyle(.secondary)
                            }
                            Spacer(minLength: 0)
                            if file.quality.detail == maximum && maximum > minimum * 1.05 {
                                Text("Sharper").foregroundStyle(.secondary)
                            }
                        }.font(.caption).frame(minHeight: 16)
                    }
                    .padding(10).panel(12)
                    .overlay(RoundedRectangle(cornerRadius: 12).stroke(selected ? Color.ocean : .clear, lineWidth: 2))
                    .help(file.file?.url.path ?? file.name)
                    .id(file.id)
                }
            }
        }
    }
}

private struct PhotoChoice: View {
    let workspace: Workspace
    let file: PhotoCandidate
    let keep: Bool
    let label: String

    var body: some View {
        if let protection = file.protection {
            Label(protection, systemImage: "lock.fill").font(.callout).foregroundStyle(.secondary)
                .help("\(file.name) · \(protection)")
        } else if let asset = file.asset, !workspace.libraryPicks.contains(asset.id),
                  workspace.libraryScan?.page.matches.contains(asset.id) != true {
            Label("Comparison copy", systemImage: "lock.fill").font(.callout).foregroundStyle(.secondary).help(file.name)
        } else if let asset = file.asset, workspace.libraryScan?.page.originals.checked(asset.id) != true {
            Label("Unchecked", systemImage: "lock.fill").font(.callout).foregroundStyle(.secondary).help(file.name)
        } else {
            let atLimit = file.asset != nil && !workspace.picked(file) && workspace.libraryPicks.count >= PhotoPage.selectionLimit
            let fixed = file.asset == nil && workspace.reports[.similar]?.groups.contains { group in
                if case .file(let url) = file.id { return group.splitKeeper == url }
                return false
            } == true
            let exactKeeper = file.asset.map {
                workspace.libraryScan?.page.originals.mustKeep($0.id, selected: workspace.libraryPicks) == true
            } ?? fixed
            Toggle(label, isOn: Binding(
                get: { workspace.picked(file) }, set: { workspace.select(file, $0) }
            ))
            .toggleStyle(.checkbox).disabled(keep || exactKeeper || atLimit).lineLimit(1).truncationMode(.middle)
            .accessibilityLabel("Select \(file.name) for \(file.asset == nil ? "Trash" : "removal in Apple Photos")")
            if keep || exactKeeper {
                Image(systemName: "lock.fill").foregroundStyle(.secondary)
                    .accessibilityLabel("Keep").help(exactKeeper ? "Keep one verified original in this set." : "At least one image in this group must stay.")
            }
        }
    }
}

struct PhotoComparison: View {
    let workspace: Workspace
    let group: [PhotoCandidate]
    @State private var zoom = 1.0
    @State private var offset = CGSize.zero
    @GestureState private var drag = CGSize.zero
    @State var left: Int
    @State var right: Int
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let selected = group.filter { workspace.picked($0) }
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("Compare images").font(.title2.bold())
                Text("\(selected.count) of \(group.count) selected")
                    .foregroundStyle(.secondary)
                Spacer()
                Text("Zoom both")
                Slider(value: $zoom, in: 1...4, step: 0.25).frame(width: 130)
                    .accessibilityLabel("Zoom both images")
                    .onChange(of: zoom) { offset = .zero }
                Button("Zoom In") { zoom = min(4, zoom + 0.5) }.disabled(zoom >= 4)
                Button("Reset") { zoom = 1; offset = .zero }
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

    private func bounded(_ delta: CGSize) -> CGSize {
        let limit = (zoom - 1) * 150
        return CGSize(width: min(limit, max(-limit, offset.width + delta.width)),
                      height: min(limit, max(-limit, offset.height + delta.height)))
    }

    private func pane(_ index: Binding<Int>, excluding other: Int, isLeft: Bool, selected: Int) -> some View {
        let current = index.wrappedValue
        let file = group[current]
        let side = isLeft ? "left" : "right"
        let picked = workspace.picked(file)
        let keep = !picked && selected == group.count - 1
        return VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 8) {
                Text(file.name).font(.headline).lineLimit(1).truncationMode(.middle)
                Spacer()
                if group.count > 2 {
                    let previous = group.indices[..<current].last { $0 != other }
                    let next = group.indices[(current + 1)...].first { $0 != other }
                    Button { if let previous { index.wrappedValue = previous } } label: { Image(systemName: "chevron.left") }
                        .disabled(previous == nil).keyboardShortcut(.leftArrow, modifiers: isLeft ? .option : [])
                        .accessibilityLabel("Previous image on the \(side)")
                    Text("\(current + 1) of \(group.count)").monospacedDigit().fixedSize()
                    Button { if let next { index.wrappedValue = next } } label: { Text("Next") }
                        .disabled(next == nil).keyboardShortcut(.rightArrow, modifiers: isLeft ? .option : [])
                        .accessibilityLabel("Next image on the \(side)")
                }
            }
            PhotoPreview(file: file, large: true, zoom: zoom, offset: bounded(drag)).id(file.id)
                .contentShape(Rectangle())
                .gesture(DragGesture().updating($drag) { value, state, _ in state = value.translation }
                    .onEnded { offset = bounded($0.translation) })
            if let asset = file.asset, let originals = workspace.libraryScan?.page.originals {
                Text(originals.description(for: asset.id))
                    .font(.callout).foregroundStyle(.secondary)
            }
            if let date = file.date {
                Text("\(file.asset == nil ? "Modified" : "Created") \(date.formatted(date: .abbreviated, time: .shortened))")
                    .font(.callout).foregroundStyle(.secondary)
            }
            if let local = file.file {
                Text(shortPath(local.url)).textSelection(.enabled).lineLimit(1).truncationMode(.middle)
                    .help(local.url.path)
            }
            Divider()
            HStack {
                PhotoChoice(workspace: workspace, file: file, keep: keep, label: file.asset == nil ? "Select for Trash" : "Select for removal")
                if keep { Text("Keep").foregroundStyle(.secondary) }
                Spacer()
                if let local = file.file { RevealButton(url: local.url) }
            }
        }
        .frame(maxWidth: .infinity).padding(12).panel(12)
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(picked ? Color.ocean : .clear, lineWidth: 2))
    }
}

struct PhotoPreview: View {
    let file: PhotoCandidate
    let large: Bool
    var zoom = 1.0
    var offset = CGSize.zero
    @State private var picture: PhotoLoader.Preview?
    @State private var failed = false

    var body: some View {
        VStack(spacing: 7) {
            ZStack {
                RoundedRectangle(cornerRadius: 7).fill(.primary.opacity(0.045))
                if let picture {
                    Image(decorative: picture.image, scale: 1).resizable().scaledToFit().scaleEffect(zoom).offset(offset)
                } else if failed {
                    Label("Preview unavailable", systemImage: "photo")
                } else {
                    ProgressView().controlSize(.small)
                }
            }.frame(height: large ? 300 : 136).clipShape(RoundedRectangle(cornerRadius: 7))
            HStack {
                Text("\(file.quality.width) × \(file.quality.height)")
                Spacer()
                if let size = file.size { Text(bytes(size)) }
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

    func load(_ file: PhotoCandidate, size: Int) -> Preview? {
        guard !Task.isCancelled else { return nil }
        return autoreleasepool {
            if let local = file.file { return SimilarImages.preview(local, maxPixelSize: size) }
            guard let asset = file.asset, let image = PhotoLibrary.preview(asset, maxPixelSize: size) else { return nil }
            return (image, asset.width, asset.height)
        }
    }
}
