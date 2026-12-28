import SwiftUI
import CoveCore

struct LibraryReview: View {
    let workspace: Workspace
    private enum Action: String {
        case close = "Close Results", rescan = "Rescan", next = "Scan Older"
    }

    @State private var replacing = false
    @State private var pending = Action.rescan
    @State private var chooseDates = false
    @State private var start = Calendar.current.date(byAdding: .year, value: -1, to: .now) ?? .now
    @State private var end = Date.now
    @State private var coverage = false

    private var dates: Range<Date>? {
        chooseDates ? PhotoLibrary.dateRange(from: start, through: end) : nil
    }

    private func perform(_ action: Action, scan: LibraryScan) {
        switch action {
        case .close:
            workspace.libraryScan = nil
            workspace.libraryPicks.removeAll()
        case .rescan:
            workspace.scanLibrary(dates: scan.batch.dates)
        case .next:
            if let next = scan.batch.next { workspace.scanLibrary(continuing: next) }
        }
    }

    private func control(_ action: Action, scan: LibraryScan) -> some View {
        Button(action.rawValue) {
            if workspace.libraryPicks.isEmpty { perform(action, scan: scan) }
            else { pending = action; replacing = true }
        }.disabled(workspace.locked)
    }

    private func scope(_ batch: PhotoLibrary.Batch) -> String {
        let first = batch.positions.isEmpty ? 0 : batch.positions.lowerBound + 1
        let page = "\(first.formatted())–\(batch.positions.upperBound.formatted()) of \(batch.total.formatted())"
        guard let dates = batch.dates else { return "All dates · \(page)" }
        let last = dates.upperBound.addingTimeInterval(-1)
        return "\(dates.lowerBound.formatted(date: .abbreviated, time: .omitted)) – \(last.formatted(date: .abbreviated, time: .omitted)) · \(page)"
    }

    var body: some View {
        if let scan = workspace.libraryScan {
            VStack(alignment: .leading, spacing: 14) {
                HStack {
                    Text(scope(scan.batch)).font(.headline)
                    Spacer()
                    if scan.batch.next != nil { control(.next, scan: scan) }
                    control(.rescan, scan: scan)
                    control(.close, scan: scan)
                }
                HStack {
                    Text("\(scan.groups.count.formatted()) preview groups · \(scan.originals.count.formatted()) exact sets · \(scan.skipped.formatted()) previews skipped")
                    Spacer()
                    Button("Coverage…") { coverage = true }.popover(isPresented: $coverage) {
                        LibraryCoverage(scan: scan)
                    }
                }
                Text((scan.limited ? "Limited Photos access. " : "") + "Only this batch was compared. Exact sets share original bytes. Keep one in each set. Other matches use previews only.")
                    .foregroundStyle(.secondary).font(.callout).fixedSize(horizontal: false, vertical: true)
                if scan.groups.isEmpty {
                    ContentUnavailableView("No similar groups in the images checked", systemImage: "photo.stack",
                        description: Text("Photos without a usable local preview are skipped. Library scans never request iCloud downloads."))
                } else {
                    PhotoGallery(workspace: workspace, groups: scan.groups, library: true)
                    HStack {
                        VStack(alignment: .leading, spacing: 3) {
                            Text("\(workspace.libraryPicks.count.formatted()) selected in Photos").font(.headline)
                            Text("Media sizes can differ from local savings. Removal can sync across devices.")
                                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        }
                        Spacer()
                        Button("Clear") { workspace.libraryPicks.removeAll() }.disabled(workspace.libraryPicks.isEmpty)
                        Button("Review Removal…") { workspace.reviewingPhotos = true }
                            .buttonStyle(.borderedProminent).controlSize(.large)
                            .disabled(workspace.libraryPicks.isEmpty || workspace.locked)
                    }
                }
            }.id(scan.date)
            .confirmationDialog("Clear your photo selections and continue?", isPresented: $replacing, titleVisibility: .visible) {
                Button(pending.rawValue) { perform(pending, scan: scan) }
                Button("Cancel", role: .cancel) {}
            }
        } else {
            VStack(spacing: 16) {
                ScanEmblem(symbol: Page.photos.icon)
                Text("Find similar photos and screenshots").font(.title.bold())
                Text("Compare local previews in batches of 10,000, newest first. Matching previews can be checked against local originals. Favorites, edits and Live Photos stay protected.")
                    .frame(maxWidth: 435)
                Text("Photos may ask for read and write access. Nothing changes until you review and confirm. Removing a photo can affect every device using iCloud Photos.")
                    .foregroundStyle(.secondary).frame(maxWidth: 435)
                Toggle("Choose a creation date range", isOn: $chooseDates).toggleStyle(.checkbox)
                if chooseDates {
                    HStack {
                        DatePicker("From", selection: $start, displayedComponents: .date)
                        DatePicker("Through", selection: $end, displayedComponents: .date)
                    }.fixedSize()
                    Text(dates == nil ? "Choose an end date on or after the start date." : "Includes both days. Photos without dates are excluded.")
                        .font(.callout).foregroundStyle(.secondary)
                }
                Button("Scan Apple Photos") { workspace.scanLibrary(dates: dates) }
                    .buttonStyle(BeaconButton()).controlSize(.large).disabled(workspace.locked || (chooseDates && dates == nil))
                Label("No iCloud downloads requested", systemImage: "lock").font(.callout).foregroundStyle(.secondary)
                Button("Compare a local folder instead") { workspace.page = .similar }.buttonStyle(.link)
            }.multilineTextAlignment(.center).lineSpacing(3).frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}

private struct LibraryCoverage: View {
    let scan: LibraryScan

    var body: some View {
        let originals = scan.originals
        VStack(alignment: .leading, spacing: 10) {
            Text("Comparison coverage").font(.headline)
            Text("\(scan.examined.formatted()) images checked · \(scan.unavailable) local previews unavailable · \(scan.unsupported) unsupported or changed · \(scan.lowDetail) low detail")
            Text("Each batch covers up to 10,000 accessible images. Matches can be missed across batches or in crowded groups where only the last 128 candidates per bucket are checked. Rescan starts over with the same dates.")
            Divider()
            Text("Original bytes").font(.headline)
            Text("\(originals.checked) checked · \(originals.matchedImages) in exact sets · \(originals.protected) protected · \(originals.unavailable) unavailable or too large · \(originals.capped) over budget")
            Text("Only eligible preview matches are compared. Each batch allows 512 local resource reads including repeat checks, up to 32 MiB each and 512 MiB total. Exact sets require matching bytes. Albums and Photos metadata can differ.")
            Text("No iCloud downloads requested. Close Results to choose different dates.")
        }.font(.callout).padding(18).frame(width: 400).fixedSize(horizontal: false, vertical: true)
    }
}

struct LibraryConfirmation: View {
    let workspace: Workspace
    let scan: LibraryScan
    let ids: Set<String>
    @State private var acknowledged = false
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let groups = scan.groups.filter { group in group.contains { $0.asset.map { ids.contains($0.id) } == true } }
        VStack(alignment: .leading, spacing: 14) {
            Text("Remove \(ids.count.formatted()) from Apple Photos?").font(.title2.bold())
            Text("With iCloud Photos, removal syncs to your other devices. To recover photos, check Recently Deleted in Photos. TidyBeacon cannot restore them from Trash or Recovery Center.")
                .fixedSize(horizontal: false, vertical: true)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 12) {
                    ForEach(groups.indices, id: \.self) { index in
                        Text("\(scan.originals.label(groups[index])) · \(index + 1)").font(.headline)
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 172), spacing: 12)], spacing: 14) {
                            ForEach(groups[index]) { item in
                                let remove = item.asset.map { ids.contains($0.id) } == true
                                VStack(alignment: .leading, spacing: 6) {
                                    PhotoPreview(file: item, large: false)
                                    Text(item.name).lineLimit(1).truncationMode(.middle).help(item.name)
                                    if let id = item.asset?.id, let number = scan.originals.number(id) {
                                        Text("Exact set \(number)").font(.caption)
                                    } else {
                                        Text("Similar preview only").font(.caption)
                                    }
                                    Label(remove ? "Remove" : "Keep", systemImage: remove ? "trash" : "checkmark.circle")
                                        .foregroundStyle(remove ? Color.red : Color.ocean)
                                }
                            }
                        }
                        Divider()
                    }
                }.padding(12)
            }.frame(height: 310).panel()
            Toggle("I understand these photos may be removed from all synced devices.", isOn: $acknowledged)
                .toggleStyle(.checkbox)
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Remove from Photos", role: .destructive) {
                    workspace.removePhotos(ids, from: scan)
                }.disabled(!acknowledged || ids.isEmpty || ids != workspace.libraryPicks)
            }
        }.padding(22).frame(width: 664)
    }
}
