import SwiftUI
import QuickLook
import CoveCore

private enum ExplorerMode: String { case map, folders, files, categories, changes }

extension Workspace {
    func explore(_ root: URL, investigating event: StorageTimeline.Event? = nil) {
        if event != nil && explorerSelection.count > 0 {
            page = .space
            error = "Review or clear your Space Explorer selection before investigating a storage drop."
            return
        }
        runScan(.space) { scanner, progress in
            try scanner.explore(root, investigating: event, progress: progress)
        } receive: {
            self.explorerSelection = ExplorerSelection()
            self.exploration = $0
        }
    }
}

struct Explorer: View {
    let workspace: Workspace
    @State private var drives = [URL]()
    @State private var revision = 0
    @State private var draft: ExplorerDraft?
    @State private var draftFailure = false
    @State private var draftRevision = 0
    @State private var resume: ExplorerDraft?
    @State private var forgetting = false

    var body: some View {
        Group {
            if let report = workspace.exploration {
                VStack(alignment: .leading, spacing: 14) {
                    HStack {
                        Label(report.name, systemImage: report.wholeVolume ? "internaldrive" : "folder")
                            .font(.headline).lineLimit(1).truncationMode(.middle).help(report.root.path)
                        Spacer()
                        if report.root == SpaceInventory.startup { diagnostics }
                        Menu("Scan Drive") { driveChoices }.fixedSize().disabled(workspace.locked)
                        choose
                        Button { workspace.explore(report.root, investigating: report.incident) } label: { Label("Rescan", systemImage: "arrow.clockwise") }
                            .disabled(workspace.locked)
                    }
                    SpaceResults(workspace: workspace, report: report, saved: { draftRevision += 1 }).id(report.date)
                }
            } else {
                VStack(spacing: 16) {
                    TileIcon(page: .space).scaleEffect(1.3).padding(.bottom, 8)
                    Text("Explore your storage").font(.title.bold())
                    Text("Map a drive or folder, see what grew and select individual files for review. Scanning leaves your files in place. External drives are read-only. macOS may ask for access.")
                        .font(.system(size: 14)).lineSpacing(3).multilineTextAlignment(.center)
                        .foregroundStyle(.secondary).frame(maxWidth: 430)
                    HStack {
                        diagnostics
                        Button("Scan Startup Disk") { workspace.explore(SpaceInventory.startup) }
                            .buttonStyle(.borderedProminent).disabled(workspace.locked)
                        choose
                    }.controlSize(.large)
                    if !drives.isEmpty {
                        Menu("Scan Connected Drive") { externalChoices }.fixedSize().disabled(workspace.locked)
                    } else {
                        Text("Connect a local drive to see it here.").font(.callout).foregroundStyle(.secondary)
                    }
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .safeAreaInset(edge: .bottom) {
            VStack(spacing: 10) {
                if workspace.exploration == nil && workspace.explorerSelection.count > 0 {
                    ExplorerFooter(workspace: workspace)
                }
                if draft != nil || draftFailure { draftBar }
            }
        }
        .task(id: draftRevision) {
            do {
                let saved = try await workspace.scanner.explorerDraft()
                guard !Task.isCancelled else { return }
                draft = saved
                draftFailure = false
                if let saved {
                    try await Task.sleep(for: .seconds(max(1, saved.expires.timeIntervalSinceNow)))
                    if !Task.isCancelled { draftRevision += 1 }
                }
            } catch is CancellationError { }
            catch {
                if !Task.isCancelled { draft = nil; draftFailure = true }
            }
        }
        .sheet(item: $resume) { saved in
            ExplorerFolderSheet(workspace: workspace, inventory: nil, folder: saved.folder, draft: saved,
                                saved: { draftRevision += 1 })
        }
        .task(id: revision) {
            let mounted = await SpaceInventory.mountedDrives()
            if !Task.isCancelled { drives = mounted }
        }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didMountNotification)) { _ in revision += 1 }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didUnmountNotification)) { _ in revision += 1 }
    }

    private var draftBar: some View {
        HStack {
            if let draft {
                Label("Draft · \(shortPath(draft.folder)) · \(draft.count) marked", systemImage: "bookmark")
                    .lineLimit(1).truncationMode(.middle).help(draft.folder.path)
                Spacer()
                Text("Expires \(draft.expires.formatted())").foregroundStyle(.secondary)
                Button("Resume Draft…") { resume = draft }
                    .disabled(workspace.exploration?.incident != nil || workspace.explorerSelection.count > 0)
                    .help("Finish or clear existing choices and close any storage investigation before resuming.")
            } else {
                Text("Couldn’t read the saved folder review.").foregroundStyle(.orange)
                Spacer()
                Button("Recheck") { draftRevision += 1 }
            }
            Button("Forget Draft…") { forgetting = true }
        }.font(.callout).disabled(workspace.locked)
        .alert("Forget this folder draft?", isPresented: $forgetting) {
            Button("Forget Draft", role: .destructive) {
                Task {
                    do {
                        if let draft { try await workspace.scanner.forgetExplorerDraft(draft) }
                        else { try await workspace.scanner.forgetDamagedExplorerDraft() }
                    } catch { workspace.error = "Couldn’t forget the draft. Recheck its status." }
                    draftRevision += 1
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: { Text("This clears the saved review only. Your files stay in place.") }
    }

    private var diagnostics: some View {
        Button("Disk Health") {
            workspace.monitorTab = .diagnostics
            workspace.page = .monitor
        }.disabled(workspace.locked)
    }

    private var choose: some View {
        Button("Choose Folder…") { workspace.chooseFolder(.space) }.disabled(workspace.locked)
    }

    @ViewBuilder private var driveChoices: some View {
        Button("Startup Disk") { workspace.explore(SpaceInventory.startup) }
        if !drives.isEmpty { Divider(); externalChoices }
    }

    private var externalChoices: some View {
        ForEach(drives, id: \.self) { drive in
            Button(drive.lastPathComponent) { workspace.explore(drive) }
        }
    }
}

private struct SpaceResults: View {
    private struct ReviewFolder: Identifiable { let id: URL }
    let workspace: Workspace
    let report: SpaceInventory
    let saved: () -> Void
    @State private var trail: [URL] = []
    @State private var details = false
    @State private var eligibleFolder: URL?
    @State private var reviewFolder: ReviewFolder?
    @SceneStorage("explorerMode") private var savedMode = ExplorerMode.map
    @State private var incidentMode = ExplorerMode.changes
    private var currentMode: Binding<ExplorerMode> { report.incident == nil ? $savedMode : $incidentMode }
    private var mode: ExplorerMode { currentMode.wrappedValue }
    private var root: URL { report.root }
    private var folder: URL { trail.last ?? root }
    private var summaryMode: Bool { mode == .categories || mode == .changes }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("\(bytes(report.measured)) measured").fontWeight(.medium)
                if let used = report.used {
                    if used >= report.measured {
                        Text("· \(bytes(used - report.measured)) unaccounted for")
                    } else {
                        Text("· \(bytes(report.measured - used)) above volume usage")
                    }
                }
                Spacer()
                if !summaryMode, eligibleFolder == folder {
                    Button("Review Folder…") { reviewFolder = ReviewFolder(id: folder) }
                        .disabled(workspace.locked)
                        .help("Check documents and media in this folder and its subfolders")
                }
                Button(report.skipped > 0 ? "\(report.skipped.formatted()) skipped" : "Scan details") {
                    details.toggle()
                }.popover(isPresented: $details) { coverage }
            }.font(.callout).foregroundStyle(.secondary)
            if report.summarized {
                Label("Large scan · Open a folder for a fresh, detailed scan.", systemImage: "folder.badge.magnifyingglass")
                    .font(.callout).foregroundStyle(.secondary)
            }
            HStack(spacing: 10) {
                Button { _ = trail.popLast() } label: { Image(systemName: "chevron.left") }
                    .keyboardShortcut("[", modifiers: .command)
                    .disabled(trail.isEmpty || summaryMode).accessibilityLabel("Back to parent folder")
                if !trail.isEmpty && !summaryMode {
                    Menu {
                        Button(report.name) { trail.removeAll() }
                        ForEach(trail.dropLast(), id: \.self) { ancestor in
                            Button(ancestor.lastPathComponent) {
                                trail = Array(trail.prefix { $0 != ancestor }) + [ancestor]
                            }
                        }
                    } label: { Image(systemName: "ellipsis") }
                    .fixedSize().accessibilityLabel("Enclosing folders")
                }
                Text(summaryMode || trail.isEmpty ? "All items" : folder.lastPathComponent)
                    .font(.headline).lineLimit(1).truncationMode(.middle).help(summaryMode ? root.path : folder.path)
                Spacer()
                Picker("Show", selection: currentMode) {
                    Text("Map").tag(ExplorerMode.map)
                    Text("List").tag(ExplorerMode.folders)
                    Text("Largest files").tag(ExplorerMode.files)
                    Text("Categories").tag(ExplorerMode.categories)
                    Text("What Grew?").tag(ExplorerMode.changes)
                }.labelsHidden().pickerStyle(.segmented).fixedSize()
            }
            if mode == .changes {
                StorageChanges(workspace: workspace, inventory: report) { url, review in
                    if review { reviewFolder = ReviewFolder(id: url) }
                    else { trail = [url]; currentMode.wrappedValue = .folders }
                }
            } else if mode == .categories {
                categories
            } else if folder != root && (report.summarized || mode == .files) {
                Inspection(title: "Reading \(folder.lastPathComponent)…", load: { [scanner = workspace.scanner, folder, incident = report.incident] in
                    try scanner.explore(folder, investigating: incident)
                }) { focused in
                    if focused.skipped > 0 {
                        Text("\(focused.skipped.formatted()) skipped in this folder.").foregroundStyle(.secondary)
                    }
                    breakdown(focused)
                }.id(folder)
            } else {
                breakdown(report)
            }
            if report.incident != nil {
                HStack {
                    Label("Read-only investigation · What Grew? shows the drop interval.", systemImage: "lock")
                    Spacer()
                    Button("Close Investigation") { workspace.exploration = nil }.disabled(workspace.locked)
                }.font(.callout)
            } else {
                ExplorerFooter(workspace: workspace)
            }
        }
        .task(id: folder) {
            let candidate = folder
            let allowed = await report.canReviewFolder(candidate)
            if !Task.isCancelled { eligibleFolder = allowed ? candidate : nil }
        }
        .sheet(item: $reviewFolder) { scope in
            ExplorerFolderSheet(workspace: workspace, inventory: report, folder: scope.id, saved: saved)
        }
    }

    private func breakdown(_ inventory: SpaceInventory) -> some View {
        Breakdown(workspace: workspace, report: inventory, folder: folder, mode: currentMode) { trail.append($0) }
            .id(folder).id(mode == .files)
    }

    private var coverage: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Read-only scan · \(report.files.formatted()) files").font(.headline)
            Text(report.date.formatted())
            Text("Allocated blocks can overlap on APFS. Snapshots, file system data, protected locations and ignored paths can leave part of the volume unaccounted for.")
            Text("Links, online-only items, other mounts and volume indexes are excluded. Hard links count once. \(report.ignored.formatted()) ignored.")
            if report.wholeVolume || report.protected > 0 {
                Text("Scans skip other users’ private homes on this Mac, selected system databases and credential folders. \(report.protected.formatted()) protected locations excluded.")
            }
            if report.summarized {
                Text("This large scan keeps top-level sizes, categories and the largest 1,000 files. Open a folder for details.")
            }
            if report.wholeVolume && report.used == nil { Text("Volume usage is unavailable.") }
            if report.skipped > 0 {
                Text("Couldn’t inspect \(report.skipped.formatted()) locations").fontWeight(.semibold)
                ScrollView { Text(report.issues.joined(separator: "\n")).textSelection(.enabled) }.frame(maxHeight: 155)
            }
        }.padding(18).frame(width: 365)
    }

    private var categories: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("By category").font(.title2.bold())
            Text("Estimates use folder names and file types. Review tools scan their own locations on this Mac.")
                .font(.callout).foregroundStyle(.secondary)
            ScrollView {
                ForEach(SpaceCategory.allCases.sorted { size($0) > size($1) }, id: \.self) { category in
                    let page = tool(category)
                    HStack(spacing: 12) {
                        Image(systemName: page.icon).foregroundStyle(page.color).frame(width: 26)
                        VStack(alignment: .leading, spacing: 6) {
                            HStack {
                                Text(category.rawValue).fontWeight(.medium)
                                Spacer()
                                Text(bytes(size(category))).monospacedDigit()
                            }
                            ProgressView(value: Double(size(category)), total: Double(max(1, report.measured)))
                                .tint(page.color).accessibilityHidden(true)
                        }
                        Button(page.rawValue) { workspace.page = page }
                            .frame(width: 150, alignment: .trailing)
                    }.frame(height: 48)
                }
            }
        }.padding(18).panel()
    }

    private func size(_ category: SpaceCategory) -> Int64 { report.categories[category] ?? 0 }

    private func tool(_ category: SpaceCategory) -> Page {
        switch category {
        case .applications: .uninstaller
        case .developer: .developer
        case .documents: .files
        case .media: .similar
        case .caches: .cleanup
        case .models: .ai
        case .cloud: .cloud
        case .other: .advanced
        }
    }
}

private struct Breakdown: View {
    let workspace: Workspace
    let report: SpaceInventory
    let folder: URL
    @Binding var mode: ExplorerMode
    private var largest: Bool { mode == .files }
    let enter: (URL) -> Void
    @State private var entries: [SpaceEntry]?
    @State private var preview: URL?
    @State private var map = SpaceMap([])
    private let colors: [Color] = [.ocean, .tide, .teal, .indigo, .cyan, .orange]

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let entries {
                if entries.isEmpty {
                    ContentUnavailableView("No files to show", systemImage: "folder",
                                           description: Text("No local files could be measured here. Check Scan details for skipped locations."))
                } else if mode == .map && map.total > 0 {
                    FolderMap(workspace: workspace, report: report, entries: entries, map: map,
                              enter: enter, preview: showPreview, showList: { mode = .folders })
                } else {
                    Text(largest ? "\(bytes(map.total)) · \(entries.count.formatted()) largest files" : "\(bytes(map.total)) on disk")
                        .font(.title2.bold())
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
            let rows = await report.entries(in: folder, largest: largest)
            guard !Task.isCancelled else { return }
            map = SpaceMap(rows)
            entries = rows
        }
        .quickLookPreview($preview)
    }

    private func showPreview(_ entry: SpaceEntry) {
        guard let url = entry.previewURL() else {
            workspace.error = "This file changed or is no longer accessible. Rescan before previewing it."
            return
        }
        preview = url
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
            if !entry.folder {
                ExplorerPick(workspace: workspace, inventory: report, entry: entry)
            }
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
            if entry.canPreview {
                Button { showPreview(entry) } label: { Image(systemName: "eye") }.buttonStyle(.borderless)
                    .accessibilityLabel("Preview \(entry.id.lastPathComponent)").help("Quick Look")
            }
            RevealButton(url: entry.id)
        }.padding(.trailing, 8)
    }
}

struct ExplorerPick: View {
    let workspace: Workspace
    let inventory: SpaceInventory
    let entry: SpaceEntry
    var tile = false
    @State private var eligible = false
    private var selected: Bool { workspace.explorerSelection.contains(entry.id) }

    var body: some View {
        Color.clear.frame(width: tile ? 24 : 18, height: tile ? 24 : 18)
            .overlay {
                if eligible || selected {
                    Button {
                        if selected { workspace.explorerSelection.remove(entry.id) }
                        else if !workspace.explorerSelection.select(entry, in: inventory) {
                            eligible = false
                            workspace.error = "This file changed or is protected. Rescan before selecting it."
                        }
                    } label: {
                        Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                            .font(.system(size: tile ? 20 : 17, weight: .medium))
                            .foregroundStyle(tile ? Color.white : selected ? Color.ocean : Color.secondary)
                            .background(tile ? Color.black.opacity(0.3) : .clear, in: Circle())
                            .frame(width: 24, height: 24).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain).disabled(workspace.locked)
                    .accessibilityLabel("\(selected ? "Deselect" : "Select") \(entry.id.lastPathComponent)")
                    .help(selected ? "Remove from selection" : "Select for review")
                }
            }
            .task(id: entry.id) {
                eligible = false
                let allowed = await inventory.selectable(entry)
                if !Task.isCancelled { eligible = allowed }
            }
    }
}

extension Workspace {
    func reviewExplorerSelection() {
        guard rulesAreCurrent() else { return }
        runScan(.space) { [picked = explorerSelection] scanner, progress -> (TrashPlan?, ExplorerSelection.Review?) in
            progress("Rechecking selected files", 0)
            do { return (try picked.plan(using: scanner), nil) }
            catch is CancellationError { throw CancellationError() }
            catch { return (nil, try await picked.recheck(using: scanner)) }
        } receive: { [self] result in
            if let plan = result.0 { self.plan = plan }
            else { changedExplorerFiles = result.1 }
        }
    }
}

private struct ExplorerFooter: View {
    let workspace: Workspace
    @State private var showSelection = false
    private var picked: ExplorerSelection { workspace.explorerSelection }

    var body: some View {
        if picked.count == 0 {
            Text("Select local documents, media, archives and installers using the circles. Protected locations and external drives are read-only.")
                .foregroundStyle(.secondary).font(.callout).fixedSize(horizontal: false, vertical: true)
        } else {
            HStack(spacing: 12) {
                Button("\(picked.count.formatted()) selected") { showSelection.toggle() }
                    .popover(isPresented: $showSelection) { selection }
                Text("\(bytes(picked.bytes)) on disk").font(.headline).monospacedDigit()
                Spacer()
                Button("Clear") { workspace.explorerSelection = ExplorerSelection() }
                Button("Review Selection") { workspace.reviewExplorerSelection() }.buttonStyle(.borderedProminent)
            }.disabled(workspace.locked)
        }
    }

    private var selection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Selected across folders").font(.headline)
            Text("Starting a new scan clears this selection.").foregroundStyle(.secondary)
            ScrollView {
                LazyVStack(spacing: 12) {
                    ForEach(picked.selected) { file in
                        HStack {
                            Text(shortPath(file.url)).lineLimit(1).truncationMode(.middle).help(file.url.path)
                            Spacer()
                            Text(bytes(file.allocated)).monospacedDigit()
                            RevealButton(url: file.url)
                            Button {
                                if picked.count == 1 { showSelection = false }
                                workspace.explorerSelection.remove(file.url)
                            } label: { Image(systemName: "minus.circle") }
                                .buttonStyle(.borderless)
                                .accessibilityLabel("Deselect \(file.url.lastPathComponent)")
                        }
                    }
                }
            }.frame(height: min(240, CGFloat(picked.count) * 36))
        }.padding(18).frame(width: 430)
    }
}
