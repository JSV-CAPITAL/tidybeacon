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
    @State private var filtering = false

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
            if scan.batch.next != nil { workspace.scanLibrary(continuing: scan) }
        }
    }

    private func control(_ action: Action, scan: LibraryScan) -> some View {
        Button(action.rawValue) {
            if action == .next || workspace.libraryPicks.isEmpty { perform(action, scan: scan) }
            else { pending = action; replacing = true }
        }.disabled(workspace.locked)
    }

    private func scope(_ batch: PhotoLibrary.Batch) -> String {
        let page = "\(batch.positions.upperBound.formatted()) of \(batch.total.formatted()) scanned"
        guard let dates = batch.dates else { return "All dates · \(page)" }
        let last = dates.upperBound.addingTimeInterval(-1)
        return "\(dates.lowerBound.formatted(date: .abbreviated, time: .omitted)) – \(last.formatted(date: .abbreviated, time: .omitted)) · \(page)"
    }

    var body: some View {
        if let scan = workspace.libraryScan {
            let page = scan.page
            let counts = scan.coverage
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text(scope(scan.batch)).font(.headline)
                    Spacer()
                    if scan.batch.next != nil { control(.next, scan: scan) }
                    control(.rescan, scan: scan)
                    control(.close, scan: scan)
                }
                HStack {
                    Text("\(counts.groups.formatted()) groups · \(counts.exactSets.formatted()) exact sets · \(counts.unchecked.formatted()) unchecked")
                    Spacer()
                    if counts.pending + counts.unavailable > 0 {
                        Button(counts.pending > 0 ? "Check More Originals" : "Retry Unavailable") {
                            workspace.scanLibrary(continuing: scan, originalsOnly: true)
                        }.disabled(workspace.locked)
                    }
                    Button("Coverage…") { coverage = true }.popover(isPresented: $coverage) {
                        LibraryCoverage(scan: scan)
                    }
                }
                PhotoDraftControls(workspace: workspace, scan: scan)
                if scan.limited || scan.skipped + scan.stale + scan.droppedSelections > 0 {
                    Label((scan.limited ? "Limited access. " : "") + "\(scan.skipped) skipped · \(scan.stale) excluded after changes · \(scan.droppedSelections) selections dropped this pass.",
                          systemImage: "exclamationmark.triangle").font(.callout).foregroundStyle(.secondary)
                }
                if counts.groups == 0 {
                    ContentUnavailableView("No similar groups in the images checked", systemImage: "photo.stack",
                        description: Text("Photos without a usable local preview are skipped. Library scans never request iCloud downloads."))
                } else {
                    HStack {
                        Button(page.filter == PhotoFilter() ? "Filters…" : "Edit Filters…") { filtering = true }
                            .popover(isPresented: $filtering) { LibraryFilters(workspace: workspace, page: page) }
                        if page.filter != PhotoFilter() {
                            Button("Reset") { workspace.showPhotos(.init(), number: 0) }.buttonStyle(.link)
                        }
                        Text("\(page.count.formatted()) matches · \(page.filter.confidence.rawValue)").foregroundStyle(.secondary)
                        Spacer()
                        if page.last > 0 {
                            Button { workspace.showPhotos(page.filter, number: page.number - 1) } label: {
                                Image(systemName: "chevron.left")
                            }.accessibilityLabel("Previous photos").disabled(page.number == 0)
                            Text("\(page.number + 1) of \(page.last + 1)").monospacedDigit()
                            Button { workspace.showPhotos(page.filter, number: page.number + 1) } label: {
                                Image(systemName: "chevron.right")
                            }.accessibilityLabel("Next photos").disabled(page.number == page.last)
                        }
                    }.disabled(workspace.locked)
                    if page.groups.isEmpty {
                        ContentUnavailableView("No matches for these filters", systemImage: "photo.stack",
                            description: Text("Reset filters or check more originals. Sizes may be unavailable."))
                    } else {
                        PhotoGallery(workspace: workspace, groups: page.groups, library: true)
                    }
                    HStack {
                        VStack(alignment: .leading, spacing: 3) {
                            Text("\(workspace.libraryPicks.count.formatted()) selected · up to \(PhotoPage.selectionLimit) per review").font(.headline)
                            Text("Keep a checked original in each group. Media estimates can differ from local savings. Removal can sync across devices.")
                                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        }
                        Spacer()
                        Button("Clear") { workspace.libraryPicks.removeAll() }.disabled(workspace.libraryPicks.isEmpty)
                        Button("Review Removal…") { workspace.reviewPhotos() }
                            .buttonStyle(.borderedProminent).controlSize(.large)
                            .disabled(workspace.libraryPicks.isEmpty || workspace.locked)
                    }
                }
            }.id(scan.id)
            .confirmationDialog("Clear your photo selections and continue?", isPresented: $replacing, titleVisibility: .visible) {
                Button(pending.rawValue) { perform(pending, scan: scan) }
                Button("Cancel", role: .cancel) {}
            }
        } else {
            VStack(spacing: 16) {
                ScanEmblem(symbol: Page.photos.icon)
                Text("Find similar photos and screenshots").font(.title.bold())
                Text("Compare local previews in batches of 10,000, newest first. A temporary index compares all scanned batches until you close the results. Favorites, edits and Live Photos stay protected.")
                    .frame(maxWidth: 435)
                Text("Photos may ask for read and write access. Nothing changes until you review and confirm. Removing a photo can affect every device using iCloud Photos.")
                    .foregroundStyle(.secondary).frame(maxWidth: 435)
                PhotoDraftControls(workspace: workspace, scan: nil)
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

private struct PhotoDraftControls: View {
    let workspace: Workspace
    let scan: LibraryScan?
    @State private var draft: PhotoDraft?
    @State private var failed = false
    @State private var revision = 0
    @State private var save = false
    @State private var resume = false
    @State private var forget = false

    var body: some View {
        HStack {
            if failed {
                Text("Couldn’t read the Photos draft.").foregroundStyle(.orange)
                Button("Recheck") { revision += 1 }
            } else if let draft {
                Label("\(draft.count) saved marks · expires \(draft.expires.formatted())", systemImage: "bookmark")
                if scan == nil { Button("Resume Draft…") { resume = true } }
            }
            if draft != nil || failed { Button("Forget Draft…") { forget = true } }
            if let scan {
                Spacer()
                if scan.submitted > 0 {
                    Text("\(scan.submitted) held out").help("Previously submitted or uncertain items are excluded from this review. Check Recently Deleted in Photos.")
                }
                Button(draft == nil ? "Save Draft…" : "Update Draft…") { save = true }.disabled(failed)
            }
        }.font(.callout).disabled(workspace.locked)
        .task(id: revision) {
            do {
                let saved = try await workspace.scanner.photoDraft()
                try Task.checkCancellation()
                draft = saved
                failed = false
                if let saved {
                    try await Task.sleep(for: .seconds(max(1, saved.expires.timeIntervalSinceNow)))
                    revision += 1
                }
            } catch is CancellationError { }
            catch { if !Task.isCancelled { draft = nil; failed = true } }
        }
        .alert(draft == nil ? "Save a private Photos draft?" : "Replace the saved Photos draft?", isPresented: $save) {
            Button("Save Draft") { workspace.savePhotoDraft(draft) }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Store the scope, progress, filters, page and hashed references to choices and keepers on this Mac for seven days. Submitted items are excluded before removal. No pictures or approvals are saved. Save again to keep later edits.")
        }
        .alert("Rebuild this Photos review?", isPresented: $resume) {
            Button("Resume Draft") { if let draft { workspace.resumePhotoDraft(draft) } }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Recheck local previews and originals in batches using current Photos access. The previous review covered \(draft?.examined.formatted() ?? "0") images. This can take time. Only unchanged choices return for fresh confirmation. \(draft?.excluded ?? 0) previous or uncertain submissions stay excluded.")
        }
        .alert("Forget this Photos draft?", isPresented: $forget) {
            Button("Forget Draft", role: .destructive) {
                Task {
                    do { try await workspace.scanner.forgetPhotoDraft(draft) }
                    catch { workspace.error = "Couldn’t forget the draft. Check its status." }
                    revision += 1
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: { Text("Only the saved review and its exclusions are cleared. Your photos stay in place.") }
    }
}

private struct LibraryFilters: View {
    let workspace: Workspace
    @State private var filter: PhotoFilter
    @State private var dates: Bool
    @State private var start: Date
    @State private var end: Date
    @Environment(\.dismiss) private var dismiss

    init(workspace: Workspace, page: PhotoPage) {
        self.workspace = workspace
        _filter = State(initialValue: page.filter)
        _dates = State(initialValue: page.filter.dates != nil)
        _start = State(initialValue: page.filter.dates?.lowerBound ?? Calendar.current.date(byAdding: .year, value: -1, to: .now) ?? .now)
        _end = State(initialValue: page.filter.dates?.upperBound.addingTimeInterval(-1) ?? .now)
    }

    var body: some View {
        let range = PhotoLibrary.dateRange(from: start, through: end)
        VStack(alignment: .leading, spacing: 12) {
            Text("Filter across scanned batches").font(.headline)
            Picker("Confidence", selection: $filter.confidence) {
                ForEach(PhotoFilter.Confidence.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }
            Picker("Original size", selection: $filter.minimumMiB) {
                Text("Any size").tag(0)
                ForEach([1, 5, 10, 20, 32], id: \.self) { size in Text("At least \(size) MiB").tag(size) }
            }
            Toggle("Screenshots only", isOn: $filter.screenshots).toggleStyle(.checkbox)
            Toggle("Filter by creation date", isOn: $dates).toggleStyle(.checkbox)
            if dates {
                HStack {
                    DatePicker("From", selection: $start, displayedComponents: .date)
                    DatePicker("Through", selection: $end, displayedComponents: .date)
                }
                if range == nil { Text("Choose an end date on or after the start date.").foregroundStyle(.orange) }
            }
            Text("Size and date filters skip unknown values. Comparison copies may appear outside the filters so you can see what stays. Other selections remain marked.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                Button("Apply Filters") {
                    filter.dates = dates ? range : nil
                    dismiss()
                    workspace.showPhotos(filter, number: 0)
                }.disabled(dates && range == nil).keyboardShortcut(.defaultAction)
            }
        }.frame(width: 370).padding(18)
    }
}

private struct LibraryCoverage: View {
    let scan: LibraryScan

    var body: some View {
        let counts = scan.coverage
        VStack(alignment: .leading, spacing: 10) {
            Text("Comparison coverage").font(.headline)
            Text("\(scan.examined.formatted()) of \(scan.batch.total.formatted()) accessible images across \(scan.batchNumber) batch\(scan.batchNumber == 1 ? "" : "es") · \(scan.unavailable) local previews unavailable · \(scan.unsupported) unsupported or changed · \(scan.lowDetail) low detail")
            Text("Scan Older compares up to 10,000 more images against all indexed previews. The temporary index closes with these results. \(scan.stale.formatted()) images left because a member of their group changed or became inaccessible.")
            Divider()
            Text("Originals in preview groups").font(.headline)
            Text("\(counts.checked) of \(counts.images) checked · \(counts.exactImages) in exact sets · \(counts.checked - counts.exactImages) similar only")
            Text("\(counts.pending) pending · \(counts.protected) protected · \(counts.unavailable) unavailable · \(counts.oversized) over 32 MiB")
            Text("Each pass allows 512 local reads including repeat checks, up to 32 MiB each and 512 MiB total. Check more to finish pending comparisons or retry unavailable originals. Exact sets require matching bytes. Albums and metadata can differ.")
            Text("Ranking uses checked originals across a whole group. It keeps one of each exact set, or the largest checked image for similar groups. Filters may hide some images.")
            Text("No iCloud downloads requested. Media sizes can differ from local savings. Close Results to start a different scan.")
        }.font(.callout).padding(18).frame(width: 400).fixedSize(horizontal: false, vertical: true)
    }
}

struct LibraryConfirmation: View {
    let workspace: Workspace
    let scan: LibraryScan
    let review: PhotoPage
    private var ids: Set<String> { review.matches }
    @State private var acknowledged = false
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let groups = review.groups
        VStack(alignment: .leading, spacing: 14) {
            Text("Remove \(ids.count.formatted()) from Apple Photos?").font(.title2.bold())
            Text("With iCloud Photos, removal syncs to your other devices. To recover photos, check Recently Deleted in Photos. TidyBeacon cannot restore them from Trash or Recovery Center.")
                .fixedSize(horizontal: false, vertical: true)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 12) {
                    ForEach(groups.indices, id: \.self) { index in
                        Text("\(review.originals.label(groups[index])) · \(index + 1)").font(.headline)
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 172), spacing: 12)], spacing: 14) {
                            ForEach(groups[index]) { item in
                                let remove = item.asset.map { ids.contains($0.id) } == true
                                VStack(alignment: .leading, spacing: 6) {
                                    PhotoPreview(file: item, large: false)
                                    Text(item.name).lineLimit(1).truncationMode(.middle).help(item.name)
                                    if let id = item.asset?.id { Text(review.originals.description(for: id)).font(.caption) }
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
