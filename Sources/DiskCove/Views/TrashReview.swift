import SwiftUI
import QuickLook
import CoveCore

struct TrashReview: View {
    let workspace: Workspace
    @State private var revision = 0

    var body: some View {
        let drive = workspace.trashDrive
        let session = workspace.trashCleanupID
        let started = session != nil || drive != nil || revision > 0 || workspace.reviewTool == .trash
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                if let session {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Trash · This cleanup").font(.title2.bold())
                        if let date = workspace.history?.records.first(where: { $0.cleanupID == session })?.date {
                            Text(date.formatted(date: .abbreviated, time: .standard)).font(.callout).foregroundStyle(.secondary)
                        }
                    }
                    Button("Keep in Trash") { workspace.page = .activity }.tint(.ocean).disabled(workspace.locked)
                } else if let drive {
                    Text("Trash · \(drive.name)").font(.title2.bold()).lineLimit(1).truncationMode(.middle)
                    Button("Devices") { workspace.monitorTab = .devices; workspace.page = .monitor }
                    Button("All Volumes") { workspace.trashDrive = nil; revision += 1 }
                        .disabled(workspace.locked)
                } else {
                    Text("Trash by volume").font(.title2.bold())
                }
                Spacer()
                if session == nil, drive == nil, workspace.history?.records.contains(where: { $0.recovery != nil }) == true {
                    Button("Recovery Center") {
                        workspace.page = .activity
                        workspace.showingRecovery = true
                    }
                }
                if started {
                    Button { revision += 1 } label: { Label("Rescan", systemImage: "arrow.clockwise") }
                        .disabled(workspace.locked)
                }
            }
            TrashInterruptionReview(workspace: workspace)
            if !started {
                ContentUnavailableView {
                    Label("See what’s still taking up space", systemImage: "trash")
                } description: {
                    Text("Review Trash on this Mac and connected drives. Preview files, put back eligible items or choose files for permanent deletion. macOS may request access.")
                } actions: {
                    Button("Scan Trash") { revision += 1 }
                        .buttonStyle(.borderedProminent).controlSize(.large).disabled(workspace.locked)
                }
            } else if let history = workspace.history {
                Inspection(title: "Measuring Trash…", load: { [inventory = workspace.trashInventory, ignored = workspace.ignored] in
                    if let session { return try inventory.scan(cleanupID: session, history: history, ignoring: ignored) }
                    if let drive { return try inventory.scan(drive: drive, ignoring: ignored) }
                    return try inventory.scan(ignoring: ignored, history: history)
                }) { report in
                    TrashResults(workspace: workspace, report: report)
                }.id(session).id(drive?.id).id(revision).id(workspace.trashRevision)
            } else {
                ProgressView("Reading activity…")
            }
        }
    }
}

private struct TrashResults: View {
    let workspace: Workspace
    let report: TrashReport
    @State private var search = ""
    @State private var order = TrashReport.Order.size
    @State private var selected = Set<URL>()
    @State private var preview: URL?
    @State private var review: TrashDeletion?

    var body: some View {
        let groups = report.bins.map { ($0, $0.shown(search: search, order: order)) }
        let shown = Set(groups.flatMap { $0.1.filter(\.canDelete).map(\.id) })
        let allSelected = shown.isSubset(of: selected)
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    Text("\(bytes(report.bins.reduce(0) { $0 + $1.bytes })) in Trash").font(.headline)
                    Text("\(bytes(report.deletableBytes)) selectable for deletion").font(.callout).foregroundStyle(.secondary)
                }.fixedSize()
                Spacer()
                Picker("Sort by", selection: $order) {
                    ForEach(TrashReport.Order.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }.labelsHidden().fixedSize()
                TextField("Search items", text: $search).textFieldStyle(.roundedBorder).frame(maxWidth: 215)
            }
            if report.cleanupID != nil {
                Text("Only verified items from this cleanup appear here. Changed, unverified or protected items are skipped. Keep them in Trash or put back eligible items. Only selected files can be permanently deleted.")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            if report.incompleteVolumes || report.bins.contains(where: \.unavailable) {
                Label("Some locations couldn’t be read. Check Trash in Finder or review Full Disk Access in System Settings.",
                      systemImage: "exclamationmark.triangle").foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Button(allSelected && !shown.isEmpty ? "Deselect Shown" : "Select Shown") {
                    if allSelected { selected.subtract(shown) } else { selected.formUnion(shown) }
                }.disabled(shown.isEmpty)
                Button("Clear") { selected.removeAll() }.disabled(selected.isEmpty)
                Spacer()
                if !selected.isSubset(of: shown) {
                    Text("\(selected.subtracting(shown).count.formatted()) selected outside search").foregroundStyle(.orange)
                }
            }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(groups, id: \.0.id) { bin, items in
                        HStack {
                            Label(bin.name, systemImage: bin.id.lastPathComponent == ".Trash" ? "house" : "externaldrive")
                                .lineLimit(1).truncationMode(.middle)
                            Spacer()
                            if bin.skipped > 0 { Text("\(bin.skipped.formatted()) skipped").foregroundStyle(.secondary) }
                            Text(bin.unavailable ? "Unavailable" : bytes(bin.bytes)).fontWeight(.semibold).monospacedDigit()
                        }.padding(.vertical, 14)
                        if items.isEmpty && !bin.unavailable {
                            Text(search.isEmpty ? "No eligible items found" : "No matching items")
                                .foregroundStyle(.secondary).padding(.bottom, 14)
                        }
                        ForEach(items) { item in
                            Divider()
                            row(item)
                        }
                    }
                }.padding(.horizontal, 16)
            }.panel()
            if let plan = TrashDeletion(report: report, selection: selected) {
                let receipts = plan.items.filter(\.canRestore).compactMap(\.receipt)
                HStack(spacing: 10) {
                    Text("\(plan.count.formatted()) selected · \(bytes(plan.bytes))").font(.headline).monospacedDigit()
                    Spacer()
                    if receipts.count == plan.count && Set(receipts.map(\.destinationKey)).count == receipts.count {
                        Button("Put Back Selected…") { putBack(receipts) }.tint(.ocean)
                    }
                    Button("Review Deletion…") { preview = nil; review = plan }.foregroundStyle(.red)
                }
            } else {
                Text("Totals include all measured items. Only eligible individual files can be deleted. Recovery Center can put back verified files and folders still in Trash.")
                    .foregroundStyle(.secondary).font(.callout).fixedSize(horizontal: false, vertical: true)
            }
        }
        .disabled(workspace.locked)
        .quickLookPreview($preview)
        .sheet(item: $review) { plan in
            TrashConfirmation(plan: plan, workspace: workspace)
        }
    }

    private func row(_ item: TrashReport.Item) -> some View {
        HStack(spacing: 11) {
            if item.canDelete {
                Toggle("Select \(item.id.lastPathComponent)", isOn: Binding(get: { selected.contains(item.id) },
                    set: { on in
                        if on { selected.insert(item.id) } else { selected.remove(item.id) }
                    })).toggleStyle(.checkbox).labelsHidden()
            } else {
                Image(systemName: item.folder ? "folder" : "lock").foregroundStyle(.secondary)
                    .accessibilityLabel(item.canRestore ? "Eligible for Put Back" : "Protected")
            }
            VStack(alignment: .leading, spacing: 3) {
                Text(verbatim: item.id.lastPathComponent).font(.headline)
                if item.folder && isReviewName(item.id.lastPathComponent) {
                    Text("Possible staging folder · Check in Finder. The name alone cannot verify it.")
                        .font(.callout).foregroundStyle(.orange)
                } else if report.cleanupID != nil, let receipt = item.receipt {
                    Text(verbatim: receipt.original.path).font(.callout).foregroundStyle(.secondary)
                } else {
                    Text("\(item.type) · Modified \(item.modified.formatted(date: .abbreviated, time: .omitted))")
                        .font(.callout).foregroundStyle(.secondary)
                }
            }.lineLimit(1).truncationMode(.middle).help(item.id.path)
            Spacer()
            if item.canRestore, let receipt = item.receipt {
                Button("Put Back…") { putBack([receipt]) }.tint(.ocean).help(receipt.original.path)
            } else if item.receipt?.application != nil {
                Button("Recovery Center") {
                    workspace.page = .activity
                    workspace.showingRecovery = true
                }.disabled(workspace.locked)
            }
            Text(bytes(item.bytes)).monospacedDigit().fixedSize()
            if item.canPreview {
                Button {
                    preview = item.previewURL()
                    if preview == nil { workspace.error = "This file changed or is unavailable. Rescan Trash before previewing." }
                } label: { Image(systemName: "eye") }.buttonStyle(.borderless)
                    .accessibilityLabel("Preview \(item.id.lastPathComponent)").help("Quick Look")
            }
            RevealButton(url: item.id)
        }.frame(height: 55)
    }

    private func isReviewName(_ name: String) -> Bool {
        ["DiskCove Review ", "TidyBeacon Review "].contains { prefix in
            name.hasPrefix(prefix) && UUID(uuidString: String(name.dropFirst(prefix.count))) != nil
        }
    }

    private func putBack(_ receipts: [TrashRecovery]) {
        preview = nil
        workspace.toolRequest = ToolRequest(action: .restore(receipts))
    }
}

private struct TrashConfirmation: View {
    let plan: TrashDeletion
    let workspace: Workspace
    @Environment(\.dismiss) private var dismiss
    @State private var phrase = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Label("Permanently delete \(plan.count.formatted()) \(plan.count == 1 ? "file" : "files")?",
                  systemImage: "exclamationmark.triangle").font(.title2.bold()).foregroundStyle(.red)
            FileUseAdvisory()
            Text("\(bytes(plan.bytes)) selected \(plan.cleanupID == nil ? "across all volumes and filters" : "from this cleanup only, including filtered selections"). This cannot be undone. Put Back and Finder recovery will no longer be available for these files.")
                .fixedSize(horizontal: false, vertical: true)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 10) {
                    ForEach(plan.items) { item in
                        HStack(alignment: .top) {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(verbatim: item.id.path).fontWeight(.medium)
                                if let receipt = item.receipt {
                                    Text("Originally \(receipt.original.path)").font(.callout).foregroundStyle(.secondary)
                                }
                            }.textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                            Spacer()
                            Text(bytes(item.bytes)).fixedSize()
                            RevealButton(url: item.id)
                        }
                        Divider()
                    }
                }.padding(14)
            }.frame(height: 190).panel(12)
            Text("A private receipt records each staged file before deletion. Interrupted deletions never resume automatically.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Text("Type DELETE to confirm").font(.headline)
            TextField("DELETE", text: $phrase)
                .textFieldStyle(.roundedBorder).accessibilityLabel("Type DELETE to confirm permanent deletion")
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Delete Permanently", role: .destructive) {
                    guard phrase == "DELETE", !workspace.locked else { return }
                    dismiss()
                    workspace.deletePermanently(plan)
                }
                .buttonStyle(.borderedProminent).tint(.red).disabled(phrase != "DELETE" || workspace.locked)
            }.controlSize(.large)
        }.padding(24).frame(width: 548)
    }
}

struct TrashInterruptionReview: View {
    let workspace: Workspace
    @State private var showing = false
    @State private var proposed: TrashInterruption?

    var body: some View {
        let reviews = workspace.history?.trashInterruptions ?? []
        if !reviews.isEmpty {
            HStack {
                Label("Interrupted Trash deletions", systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.orange).font(.headline)
                Spacer()
                Button("Review \(reviews.count) batches…") { showing = true }
                    .disabled(workspace.locked)
            }
            .sheet(isPresented: $showing) {
                VStack(alignment: .leading, spacing: 12) {
                    Text("Interrupted Trash deletions").font(.title2.bold())
                    Text("Nothing is repeated. Completed deletions cannot be undone. For untouched items, rescan Trash and make a new selection.")
                        .fixedSize(horizontal: false, vertical: true)
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 12) {
                            ForEach(reviews) { review in
                                batch(review)
                                Divider()
                            }
                        }
                    }
                    HStack {
                        Button("Open Trash in Finder") { workspace.openTrash() }
                        Button("Recheck") {
                            showing = false
                            workspace.recheckTrashInterruptions()
                        }.disabled(workspace.locked)
                        Spacer()
                        Button("Done") { showing = false }.keyboardShortcut(.cancelAction)
                    }
                }
                .padding(22).frame(width: 630, height: 438)
                .alert("Return this file to Trash?", isPresented: Binding(
                    get: { proposed != nil }, set: { if !$0 { proposed = nil } }
                ), presenting: proposed) { review in
                    Button("Cancel", role: .cancel) {}
                    Button("Return to Trash") {
                        showing = false
                        workspace.returnToTrash(review)
                    }.disabled(workspace.locked)
                } message: { review in
                    Text("Recheck the file and move it out of its staging folder to \(review.original?.path ?? "Trash"). No existing item will be replaced. The file stays in Trash. Use Finder if you need to recover it elsewhere.")
                }
            }
        }
    }

    @ViewBuilder private func batch(_ review: TrashInterruption) -> some View {
        Text(review.date, format: .dateTime.month().day().year().hour().minute()).font(.headline)
        Text("\(review.completed) completed · \(review.untouched) untouched · \(review.failed) failed")
        if let path = review.original {
            Text(verbatim: path.path).textSelection(.enabled).font(.callout)
        }
        switch review.state {
        case .none: EmptyView()
        case .untouched:
            Text("The last file was still in its original Trash location at the last check.")
        case .returned:
            Label("Returned to Trash after confirmation", systemImage: "checkmark.circle")
        case .uncertain, .stranded:
            if let folder = review.folder {
                Text(verbatim: folder.path).textSelection(.enabled).font(.callout)
            }
            if review.state == .stranded, let folder = review.folder {
                HStack {
                    Label("1 stranded file in a verified staging folder", systemImage: "folder")
                    Spacer()
                    RevealButton(url: folder)
                    Button("Return to Trash…") { proposed = review }.disabled(workspace.locked)
                }
            } else {
                Text("1 uncertain result · A missing file does not prove deletion. Check both paths in Finder. Reconnect the drive if needed, then recheck.")
                    .foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}
