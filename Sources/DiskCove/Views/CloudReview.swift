import SwiftUI
import CoveCore

struct CloudReview: View {
    let workspace: Workspace

    @State private var confirmIndex = false
    var body: some View {
        if let index = workspace.cloudInventory {
            InventoryPanel(workspace: workspace, report: index)
        } else { standard }
    }

    private var standard: some View {
        VStack(spacing: 8) {
            if workspace.cloudReport?.goalStart == nil {
                HStack {
                    Button("Saved Inventory…") { confirmIndex = true }
                        .confirmationDialog("Index recognized cloud folders on this Mac?", isPresented: $confirmIndex, titleVisibility: .visible) {
                            Button("Start or Continue") { workspace.indexCloud(.resume) }
                            Button("Clear Saved Inventory", role: .destructive) { workspace.indexCloud(.forget) }
                        } message: {
                            Text("Stores local paths, metadata, account totals and optional comparison fingerprints. The index expires after seven days on next access. Each pass commits separately. No original contents or approvals are saved.")
                        }
                    if let draft = workspace.cloudDraft {
                        Button("Recheck Draft (\(draft.count))") { workspace.scanCloud(draft.folder, restoring: draft) }
                            .help(draft.folder?.path ?? "All cloud folders")
                        Button("Forget Draft") { workspace.saveCloudDraft(nil) }
                    }
                    if let message = workspace.cloudMessage {
                        Text(message).font(.callout).foregroundStyle(.secondary)
                    }
                    Spacer()
                    if workspace.maintenance.cleanupGoal != nil {
                        Button("Check Goal Downloads") { workspace.scanGoalDownloads() }
                    } else {
                        Button("Plan Cleanup…") { workspace.settingGoal = true }
                    }
                }.disabled(workspace.locked)
            }
            review
        }.task { await workspace.loadCloudDraft() }
    }

    @ViewBuilder private var review: some View {
        if let report = workspace.cloudReport, report.goalStart == nil || report.goalStart == workspace.maintenance.cleanupGoal?.start.date {
            VStack(alignment: .leading, spacing: 12) {
                if report.goalStart != nil {
                    goalSummary(report)
                } else {
                    header(report)
                }
                if report.files.isEmpty {
                    ContentUnavailableView(report.goalStart == nil ? "No files to review" : "No additional downloads to review", systemImage: "icloud",
                        description: Text("Check that a supported drive appears in Finder and macOS allows access. Hidden items, packages, protected and online-only folders are excluded."))
                } else {
                    CloudFiles(workspace: workspace, report: report).id(report.date)
                        .onAppear { workspace.restoredCloud = nil }
                }
                if report.skipped > 0 {
                    Text("\(report.skipped.formatted()) protected, unsupported or inaccessible entries skipped.")
                        .font(.callout).foregroundStyle(.secondary)
                }
            }
        } else {
            start
        }
    }

    private func goalSummary(_ report: CloudReport) -> some View {
        let maintenance = workspace.maintenance
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label("Downloads for your goal", systemImage: "icloud").font(.headline)
                Spacer()
                if workspace.care != nil {
                    Button("Back to Plan") {
                        workspace.showingSuggestions = true
                        workspace.showResults(.overview)
                    }
                } else {
                    Button("Continue Goal…") { workspace.settingGoal = true }
                }
                Button("Check Space") { maintenance.refreshGoal() }
                Button("Rescan Downloads") { workspace.scanGoalDownloads() }
                    .disabled((maintenance.remainingGoal ?? 0) == 0)
            }
            if let gap = maintenance.remainingGoal, let disk = maintenance.goalDisk {
                Text("\(bytes(disk.available)) free · \(gap == 0 ? "Goal reached" : "\(bytes(gap)) still needed")")
                    .fontWeight(.medium).monospacedDigit()
            } else {
                Text("Goal paused. The original volume can’t be verified.").foregroundStyle(.orange)
            }
            Text("At \(report.date.formatted(date: .omitted, time: .shortened)) · \(bytes(report.total.eligible)) in eligible iCloud downloads. Estimates exclude the Trash plan and existing selections. Only measured free space counts toward your goal.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Button("Scan All Cloud Files") { workspace.scanCloud() }.buttonStyle(.link)
        }.padding(12).panel(12).disabled(workspace.locked)
    }

    private func header(_ report: CloudReport) -> some View {
        HStack {
            if let folder = report.folder {
                Label(folder == workspace.cloud.root ? "iCloud Drive" : folder.lastPathComponent, systemImage: "folder")
                    .font(.headline).lineLimit(1).truncationMode(.middle).help(folder.path)
            } else {
                Label("\(report.files.count.formatted()) files measured", systemImage: "icloud").font(.headline)
            }
            Spacer()
            if workspace.cloudDraft != nil && workspace.savingCloudDraft { ProgressView().controlSize(.small) }
            if report.folder != nil {
                Button("Scan All") { workspace.scanCloud() }.disabled(workspace.locked)
            }
            choose
            Button { workspace.scanCloud(report.folder) } label: {
                Label("Rescan", systemImage: "arrow.clockwise")
            }.disabled(workspace.locked)
        }
    }

    private var start: some View {
        VStack(spacing: 16) {
            ScanEmblem(symbol: "icloud")
            Text("See which cloud files use local storage").font(.title.bold())
            Text("See storage by account in iCloud Drive, Google Drive, Dropbox and OneDrive. Scan file details first, then optionally compare local contents to verify copies. macOS may ask for access.")
                .font(.system(size: 14)).lineSpacing(4).multilineTextAlignment(.center)
                .foregroundStyle(.secondary).frame(maxWidth: 435)
            HStack {
                Button("Scan Cloud Storage") { workspace.scanCloud() }
                    .buttonStyle(BeaconButton())
                choose
            }.controlSize(.large).padding(.top, 4).disabled(workspace.locked)
            Label("Review iCloud downloads here. Manage other providers in Finder.", systemImage: "info.circle")
                .foregroundStyle(.secondary).font(.callout)
        }.frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var choose: some View {
        Button("Choose Folder…") { workspace.chooseFolder(.cloud) }.disabled(workspace.locked)
    }
}

private struct CloudFiles: View {
    let workspace: Workspace
    let report: CloudReport
    @State private var query = ""
    @State private var providerStatus: String?
    init(workspace: Workspace, report: CloudReport) {
        self.workspace = workspace
        self.report = report
        if let draft = workspace.restoredCloud {
            _selected = State(initialValue: draft.restore(report))
            _provider = State(initialValue: draft.provider)
            _account = State(initialValue: report.accounts.keys.first { $0.root == draft.account })
            _filter = State(initialValue: draft.filter)
        }
    }
    @State private var selected = Set<URL>()
    @State private var provider: CloudProvider?
    @State private var account: CloudAccount?
    @State private var filter = CloudReport.Filter.all
    @State private var showDetails = false
    @State private var saving = false
    @State private var showOptions = false
    @State private var showMatches = true

    private var visibleFiles: [CloudFile] {
        let files = report.files.filter {
            (provider == nil || provider == $0.provider) && (account == nil || account == $0.account)
                && report.matches($0, filter: filter)
                && (query.isEmpty || $0.url.path.localizedCaseInsensitiveContains(query))
        }
        if filter == .copies {
            return files.sorted {
                $0.size == $1.size ? $0.url.lastPathComponent < $1.url.lastPathComponent : $0.size > $1.size
            }
        }
        return files
    }

    var body: some View {
        if let providerStatus { Text(providerStatus).font(.callout).foregroundStyle(.secondary) }
        if report.goalStart != nil {
            goalFiles
        } else {
            standardFiles
        }
    }

    @ViewBuilder private var goalFiles: some View {
        let providers = CloudProvider.allCases.filter { (report.providers[$0]?.local ?? 0) > 0 }
        if let active = provider ?? providers.first, let totals = report.providers[active] {
            let visible = report.files.filter { $0.provider == active && (query.isEmpty || $0.url.path.localizedCaseInsensitiveContains(query)) }
            Picker("Provider", selection: Binding(get: { active }, set: { provider = $0; query = "" })) {
                ForEach(providers, id: \.self) { client in
                    Text(client.rawValue).tag(client)
                }
            }.pickerStyle(.segmented).labelsHidden()
            HStack {
                TextField("Search files", text: $query)
                Text("\(bytes(totals.local)) local · \(active == .iCloud ? "Eligible for review" : "Finder only")")
                    .monospacedDigit().font(.callout)
            }
            Text(guidance(for: active)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            rows(visible)
            if active == .iCloud {
                selection(visible)
            } else {
                Text("Use the magnifying glass to reveal a file. Check sync first. After changing offline access, choose Check Space to measure progress.")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    @ViewBuilder private var standardFiles: some View {
        HStack {
            if let comparison = report.comparison {
                Picker("Results", selection: $showMatches) {
                    Text("Files").tag(false)
                    Text("Verified copies (\(comparison.groups.count))").tag(true)
                }.pickerStyle(.segmented).labelsHidden().fixedSize()
            } else {
                Button("Rank Local Savings") {
                query = ""
                filter = .ranked
                provider = nil
                account = nil
            }
            Text("\(bytes(report.total.eligible)) eligible · \(bytes(report.total.guided)) Finder review").font(.callout)
            }
            Spacer()
            Button("Save Draft…") { saving = true }.disabled(workspace.locked)
                .confirmationDialog("Save scope, filters and selected paths locally for seven days? This replaces the previous cloud draft.", isPresented: $saving, titleVisibility: .visible) {
                    Button("Save Draft") {
                        do {
                            workspace.saveCloudDraft(try CloudDraft(report: report, selected: selected, filter: filter,
                                                                   provider: provider, account: account?.root))
                        } catch { workspace.error = "Save at most 4,096 eligible selections." }
                    }
                }
            Button("Compare Copies…") { showOptions = true }
                .disabled(workspace.locked)
                .confirmationDialog("Compare files stored on this Mac?", isPresented: $showOptions, titleVisibility: .visible) {
                    Button("Compare Cloud Files") { compare(nil) }
                    Button("Include Local Folder…") {
                        let panel = NSOpenPanel()
                        panel.canChooseDirectories = true
                        panel.canChooseFiles = false
                        panel.resolvesAliases = false
                        panel.directoryURL = FileManager.default.homeDirectoryForCurrentUser
                        panel.message = "Choose a regular local folder inside your home. Matching files here are read-only."
                        panel.prompt = "Compare"
                        if panel.runModal() == .OK, let local = panel.url { compare(local) }
                    }
                    Button("Cancel", role: .cancel) {}
                } message: {
                    Text("This rescans the entire current scope, clears selections and reads eligible local contents. Filters don’t limit comparison. Online-only files are skipped. No files are moved or deleted.")
                }
        }
        if let comparison = report.comparison, showMatches {
            matches(comparison)
            if report.providers[.iCloud] != nil { selection(comparison.groups.flatMap(\.cloud)) }
        } else {
            files
        }
    }

    private func compare(_ local: URL?) {
        workspace.runScan(.cloud) { [folder = report.folder, cloud = workspace.cloud] scanner, progress in
            try cloud.compareCopies(in: folder, including: local, scanner: scanner, progress: progress)
        } receive: { workspace.cloudReport = $0 }
    }

    @ViewBuilder private var files: some View {
        let visible = visibleFiles
        HStack(spacing: 8) {
            if report.providers.count > 1 { card(nil, report.total) }
            ForEach(CloudProvider.allCases, id: \.self) { client in
                if let totals = report.providers[client] { card(client, totals) }
            }
        }
        let accounts = report.accounts.keys.filter { provider == nil || $0.provider == provider }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        let totals = account.flatMap { report.accounts[$0] } ?? provider.flatMap { report.providers[$0] } ?? report.total
        HStack {
            if accounts.count > 1 {
                Picker("Account", selection: Binding(get: { account }, set: { newValue in
                    if filter == .eligible && newValue != nil && newValue?.provider != .iCloud { filter = .all }
                    account = newValue
                })) {
                    Text("All accounts").tag(nil as CloudAccount?)
                    ForEach(accounts, id: \.self) { item in
                        Text(item.name).tag(Optional(item))
                    }
                }.frame(maxWidth: 330)
            } else if let only = accounts.first {
                Text(only.name).lineLimit(1).truncationMode(.middle).help(only.root.path)
            }
            Spacer()
            Text("\(bytes(totals.local)) local · \(bytes(totals.logical)) total")
                .monospacedDigit().fixedSize()
        }.font(.callout)
        HStack {
            TextField("Search files", text: $query)
            Picker("Show", selection: $filter) {
                ForEach(CloudReport.Filter.allCases, id: \.self) { choice in
                    if choice != .eligible || (report.providers[.iCloud] != nil && (activeProvider == nil || activeProvider == .iCloud)) {
                        Text(choice.rawValue).tag(choice)
                    }
                }
            }.fixedSize()
            Text("\(totals.online.formatted()) cloud only · \(totals.protected.formatted()) protected")
                .font(.callout).foregroundStyle(.secondary).fixedSize()
            Button { showDetails.toggle() } label: { Image(systemName: "info.circle") }
                .buttonStyle(.plain).accessibilityLabel("About download eligibility")
                .popover(isPresented: $showDetails) {
                    Text("Local counts allocated blocks. Total adds the full file sizes visible in this scan. Actual disk savings can vary.\n\nOnly fully uploaded, current iCloud files marked removable can be selected. Shared files, detected pins, sync errors and uncertain states stay protected. Check Keep Downloaded in Finder before removing anything you need offline.")
                        .fixedSize(horizontal: false, vertical: true).padding(18).frame(width: 330)
                }
        }
        if filter == .ranked {
            Text("Largest allocations first · \(totals.pinned) known pins · \(totals.incomplete) incomplete. Finder candidates require sync checks and don’t count toward your goal.")
                .font(.callout)
        }
        if filter == .suggestions {
            Text("At least 100 MB on disk or unchanged for 90 days. Check sync and keep anything you need offline.")
                .font(.callout)
        }
        Text(guidance(for: activeProvider)).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        rows(visible)
        if report.providers[.iCloud] != nil {
            selection(visible)
        }
    }

    @ViewBuilder private func rows(_ visible: [CloudFile]) -> some View {
        if visible.isEmpty {
            ContentUnavailableView("No matching files", systemImage: "magnifyingglass",
                description: Text("Try another provider, clear the search or show all files."))
        } else {
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(visible) { file in
                        row(file)
                        Divider().padding(.leading, 16)
                    }
                }
            }.panel().clipShape(RoundedRectangle(cornerRadius: 16))
        }
    }

    @ViewBuilder private func matches(_ comparison: CloudComparison) -> some View {
        if let folder = comparison.localFolder {
            Label("Includes \(shortPath(folder))", systemImage: "folder").lineLimit(1).truncationMode(.middle).help(folder.path)
        }
        Text("The contents matched byte for byte at comparison time. Tags and permissions can differ. Removing an iCloud download keeps the original online. Deleting a synced file in Finder can delete it everywhere.")
            .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        if comparison.skipped > 0 {
            Text("\(comparison.skipped.formatted()) changed, protected or unreadable entries skipped during comparison.")
                .font(.callout).foregroundStyle(.secondary)
        }
        if comparison.groups.isEmpty {
            ContentUnavailableView("No matching local contents", systemImage: "doc.on.doc",
                description: Text("Only groups containing a cloud file are shown. Online-only files were excluded."))
        } else {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(comparison.groups) { group in
                        Label("\(group.cloud.count + group.local.count) identical files · \(bytes(group.cloud[0].size)) each",
                              systemImage: "checkmark.circle")
                            .font(.headline).foregroundStyle(Color.ocean).padding(14)
                        ForEach(group.cloud) { file in row(file) }
                        ForEach(group.local) { file in
                            HStack {
                                Label(shortPath(file.url), systemImage: "folder").lineLimit(1).truncationMode(.middle)
                                    .help(file.url.path)
                                Spacer()
                                Text("Local folder · read-only").font(.callout).foregroundStyle(.secondary)
                                RevealButton(url: file.url)
                            }.padding(16)
                        }
                        Divider()
                    }
                }
            }.panel().clipShape(RoundedRectangle(cornerRadius: 16))
        }
    }

    private var activeProvider: CloudProvider? {
        account?.provider ?? provider ?? (report.providers.count == 1 ? report.providers.keys.first : nil)
    }

    private func guidance(for activeProvider: CloudProvider?) -> String {
        if filter == .copies { return "Matching names and sizes only. Choose Compare Copies to verify local contents." }
        switch activeProvider {
        case .google: return "Check sync in Google Drive, then choose Online only in Finder if available. Deleting a file can remove it everywhere."
        case .dropbox: return "After sync finishes, right-click in Finder and choose Make online-only if available. Avoid Delete."
        case .oneDrive: return "After sync finishes, right-click in Finder and choose Free up space if available. Avoid Delete."
        case .iCloud: return "Removing a download keeps the original in iCloud. Check Keep Downloaded in Finder first."
        case nil: return "Only iCloud downloads can be removed here. Choose a provider for Finder instructions."
        }
    }

    private func card(_ client: CloudProvider?, _ totals: CloudTotals) -> some View {
        let active = provider == client || report.providers.count == 1
        return Button {
            account = nil
            provider = client
            if filter == .eligible && client != nil && client != .iCloud { filter = .all }
        } label: {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 4) {
                    Text(client?.rawValue ?? "All drives").font(.headline)
                    if active { Image(systemName: "checkmark").font(.caption.bold()).foregroundStyle(Color.ocean) }
                }
                Text("\(bytes(totals.local)) local").monospacedDigit()
                Text("\(bytes(totals.logical)) total").font(.callout).foregroundStyle(.secondary)
            }.lineLimit(1).minimumScaleFactor(0.85)
                .frame(maxWidth: .infinity, alignment: .leading).padding(10).panel(10)
                .overlay(RoundedRectangle(cornerRadius: 10).stroke(active ? Color.ocean : .clear, lineWidth: 1.5))
                .contentShape(Rectangle())
        }.buttonStyle(.plain).accessibilityAddTraits(active ? .isSelected : [])
    }

    private func selection(_ visible: [CloudFile]) -> some View {
        let picked = selected.isEmpty ? [] : report.files.filter { $0.canRelease && selected.contains($0.url) }
        let hidden = picked.isEmpty ? 0 : picked.count - visible.lazy.filter { self.selected.contains($0.url) }.count
        return HStack {
            VStack(alignment: .leading, spacing: 4) {
                Text("\(picked.count) iCloud files selected · \(bytes(picked.reduce(0) { $0 + $1.allocated }))").font(.headline)
                if hidden > 0 {
                    Text("\(hidden) selected outside this view").foregroundStyle(.orange)
                } else if report.goalStart != nil, let remaining = workspace.maintenance.remainingGoal {
                    let gap = max(0, remaining - picked.reduce(0) { $0 + $1.allocated })
                    Text(gap > 0 ? "\(bytes(gap)) estimated gap after these downloads" : "Check measured free space after removal.")
                        .foregroundStyle(.secondary)
                } else {
                    Text("\(bytes(report.total.eligible)) eligible across this scan").foregroundStyle(.secondary)
                }
            }
            Spacer()
            Button("Clear") { selected.removeAll() }.disabled(selected.isEmpty)
            Button("Review Downloads…") {
                workspace.toolRequest = ToolRequest(action: .cloud(picked))
            }.buttonStyle(.borderedProminent).controlSize(.large).disabled(picked.isEmpty || workspace.locked)
                .disabled(report.goalStart != nil && (workspace.maintenance.remainingGoal ?? 0) == 0)
        }
    }

    private func row(_ file: CloudFile) -> some View {
        let remote = file.status == .cloudOnly
        return HStack(spacing: 12) {
            if file.canRelease {
                Toggle(file.url.lastPathComponent, isOn: Binding(get: { selected.contains(file.url) }, set: { value in
                    if value { selected.insert(file.url) } else { selected.remove(file.url) }
                })).labelsHidden().toggleStyle(.checkbox)
            } else {
                Image(systemName: remote ? "icloud" : "lock").foregroundStyle(.secondary).frame(width: 14)
            }
            VStack(alignment: .leading, spacing: 4) {
                Text(file.url.lastPathComponent).font(.headline).lineLimit(1).truncationMode(.middle)
                let folder = file.url.deletingLastPathComponent()
                let path = file.provider == .iCloud
                    ? (["iCloud Drive"] + folder.pathComponents.dropFirst(workspace.cloud.root.pathComponents.count)).joined(separator: " / ")
                    : shortPath(folder)
                Text(path).foregroundStyle(.secondary).font(.callout)
                    .lineLimit(1).truncationMode(.middle)
            }.help(file.url.path)
            Spacer()
            VStack(alignment: .trailing, spacing: 4) {
                Text(file.modified.formatted(date: .abbreviated, time: .omitted)).help("Last modified")
                Text(file.canRelease ? "Local download" : remote ? "Cloud only" : file.pinned ? "Pinned" : !file.complete ? "Incomplete" : "Check in Finder")
                    .font(.caption).foregroundStyle(.secondary)
            }
            VStack(alignment: .trailing, spacing: 4) {
                Text("\(bytes(file.allocated)) local")
                Text("\(bytes(file.size)) total").font(.caption).foregroundStyle(.secondary)
            }.monospacedDigit().frame(minWidth: 92, alignment: .trailing)
            if file.provider != .iCloud && file.suggested {
                Button("Verify") {
                    let storage = workspace.cloud
                    let rules = workspace.ignored
                    Task {
                        let verified = await Task.detached { storage.verifyProvider(file, ignoring: rules) }.value
                        workspace.maintenance.refreshGoal()
                        providerStatus = file.url.lastPathComponent + (verified
                            ? " · Same file now online-only. Rescan for new totals."
                            : " · Online-only state unconfirmed. Check sync and the file in Finder.")
                    }
                }.help("After using the provider’s online-only action in Finder, check this file again.")
            }
            IgnoreButton(workspace: workspace, url: file.url)
            RevealButton(url: file.url)
        }.padding(.horizontal, 16).frame(height: 60)
    }
}

struct InventoryPanel: View {
    let workspace: Workspace
    let report: CloudInventory
    @State private var forget = false
    @State private var verification: String?
    @State private var query = CloudInventory.Query()
    @State private var beforeFinder: Disk?

    private var searchBar: some View {
        HStack {
            TextField("Search all paths", text: $query.search).textFieldStyle(.roundedBorder)
                .onSubmit { workspace.indexCloud(.page, copies: report.copiesOnly, query: query) }
            Picker("Account", selection: $query.account) {
                Text("All accounts").tag(String?.none)
                ForEach(report.accounts) { account in
                    Text(URL(filePath: account.id, directoryHint: .isDirectory).lastPathComponent).tag(Optional(account.id))
                }
            }.labelsHidden().onChange(of: query.account) { old, value in
                if value != report.query.account { query.folder = nil; query.directOnly = false; query.mapPage = 0 }
            }
            Picker("Filter", selection: $query.filter) {
                ForEach(CloudInventory.Query.Filter.allCases, id: \.self) { Text($0.rawValue) }
            }.labelsHidden()
            Picker("Sort", selection: $query.order) {
                ForEach(CloudInventory.Query.Order.allCases, id: \.self) { Text($0.rawValue) }
            }.labelsHidden()
            Button("Apply") { workspace.indexCloud(.page, copies: report.copiesOnly, query: query) }
        }.onAppear { query = report.query }
    }

    private var recovery: some View {
        let marks = workspace.inventoryMarks
        let eligible = report.rows.map(\.file).filter(\.canRelease)
        let hidden = marks.count - eligible.count { marks[$0.url] != nil }
        let estimate = marks.values.reduce(Int64(0)) { $0 + $1.allocated }
        return VStack(alignment: .leading) {
            HStack {
                Text("\(marks.count)/100 marked · \(bytes(estimate)) estimated · \(hidden) outside page")
                Spacer()
                Button("Mark eligible") {
                    for file in eligible where workspace.inventoryMarks.count < 100 {
                        workspace.inventoryMarks[file.url] = file
                    }
                }.disabled(eligible.isEmpty || marks.count >= 100)
                Button("Clear") { workspace.inventoryMarks.removeAll() }.disabled(marks.isEmpty)
                Button("Review Downloads…") { workspace.reviewInventoryDownloads() }
                    .disabled(marks.isEmpty).buttonStyle(.borderedProminent)
            }
            HStack {
                if let gap = workspace.maintenance.remainingGoal {
                    Text("Goal gap \(bytes(gap)) · estimated after selection \(bytes(max(0,gap-estimate)))")
                    Button("Rank for Goal") {
                        workspace.maintenance.refreshGoal()
                        guard let current = workspace.maintenance.remainingGoal, current > 0 else { return }
                        var next = report.query
                        next.filter = .eligible
                        next.goalGap = current
                        workspace.indexCloud(.page, query: next)
                    }.disabled(gap <= 0)
                } else {
                    Button("Plan Cleanup…") { workspace.settingGoal = true }
                }
                Text("Only synced iCloud downloads qualify. Activity shows measured space changes.")
            }.font(.callout)
        }.disabled(query != report.query)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label("Cloud Explorer", systemImage: "icloud").font(.title2.bold())
                Button(report.query.mapOpen ? "View Files" : "Folder Map") {
                    var next = report.query
                    next.mapOpen.toggle()
                    workspace.indexCloud(.page, page: report.page, copies: report.copiesOnly, query: next)
                }
                Spacer()
                Button("Close") { workspace.cloudInventory = nil }
                Button("Forget…") { forget = true }
                    .confirmationDialog("Clear the local index and account history? Cloud files stay in place.",
                                        isPresented: $forget, titleVisibility: .visible) {
                        Button("Clear Inventory", role: .destructive) { workspace.indexCloud(.forget) }
                    }
            }
            Text("Started \(report.started.formatted()) · \(report.examined) indexed · \(report.skipped) skipped · \(report.folders) folders pending")
                .monospacedDigit()
            if report.folders > 0 || report.skipped > 0 {
                Text("Partial coverage. Hidden items, protected folders and read errors can leave gaps.").foregroundStyle(.orange)
            }
            if report.query.mapOpen {
                CloudFolderMap(workspace: workspace, report: report)
            } else {
            ScrollView(.horizontal) {
                HStack {
                    ForEach(report.accounts) { account in
                        VStack(alignment: .leading) {
                            Text(URL(filePath: account.id, directoryHint: .isDirectory).lastPathComponent).bold()
                            Text("\(bytes(account.local)) local")
                            if account.trend.count > 1 {
                                Text(account.trend.map { bytes($0) }.joined(separator: " → ")).font(.caption)
                            }
                            if let previous = account.previous, let date = account.previousDate {
                                Text("\(bytes(previous)) on \(date.formatted())")
                                if report.folders == 0 && report.skipped == 0 {
                                    Text("\(account.local >= previous ? "+" : "−")\(bytes(abs(account.local-previous))) since last full reading")
                                }
                            }
                        }.font(.callout).padding(8).panel(8)
                    }
                }
            }.fixedSize(horizontal: false, vertical: true)
            HStack {
                if report.folders > 0 {
                    Button("Continue Inventory") { workspace.indexCloud(.resume) }.buttonStyle(.borderedProminent)
                } else {
                    Button("Refresh Metadata") { workspace.indexCloud(.refresh) }
                    if report.compared + report.failed < report.candidates {
                        Button(report.compared + report.failed == 0 ? "Compare Local Copies" : "Continue Comparing") {
                            workspace.indexCloud(.compare, copies: report.copiesOnly)
                        }
                    }
                }
                Spacer()
                Button(report.copiesOnly ? "Show All" : "Copy Matches (\(report.pairs))") {
                    workspace.indexCloud(.page, copies: !report.copiesOnly)
                }
            }
            if let folder = report.query.folder {
                HStack {
                    Text((report.query.directOnly ? "Direct files · " : "Including subfolders · ") + shortPath(URL(filePath: folder, directoryHint: .isDirectory)))
                        .lineLimit(1).truncationMode(.middle)
                    Button("All folders") { workspace.indexCloud(.page, query: .init()) }
                }
            }
            searchBar
            if let gap = report.query.goalGap {
                HStack {
                    Text("Eligible downloads closest to the measured gap of \(bytes(gap)) at ranking time.").font(.callout)
                    Button("Reset Ranking") {
                        var next = report.query
                        next.goalGap = nil
                        workspace.indexCloud(.page, query: next)
                    }
                }
            }
            if report.pendingDetails > 0 {
                Button("Continue indexing \(report.pendingDetails) older records for search") {
                    workspace.indexCloud(.page, copies: report.copiesOnly)
                }
            }
            Text("\(report.count) matching · \(bytes(report.eligibleBytes)) eligible in results · inventory: \(report.online) online only · \(bytes(report.matchedBytes)) matched copies (may overlap)")
                .font(.callout)
            if query != report.query {
                Text("Apply to update results.").foregroundStyle(.orange)
            } else if report.query.filter == .recommended {
                Text("Synced iCloud downloads ≥ 100 MB or modified at least 90 days ago. Modification dates don’t prove inactivity.").font(.caption)
            }
            Text("\(report.compared) of \(report.candidates) same-size candidates checked · \(report.failed) unavailable · \(report.reused) fingerprints retained. Matches reflect the last comparison.")
                .font(.callout)
            if let verification { Text(verification).font(.callout).foregroundStyle(.secondary) }
            List(report.rows) { row in
                HStack {
                    if row.file.canRelease {
                        Toggle("Mark \(row.file.url.lastPathComponent)", isOn: Binding(
                            get: { workspace.inventoryMarks[row.id] != nil },
                            set: { value in
                                if !value { workspace.inventoryMarks[row.id] = nil }
                                else if workspace.inventoryMarks.count < 100 { workspace.inventoryMarks[row.id] = row.file }
                            })).labelsHidden().toggleStyle(.checkbox)
                            .disabled(query != report.query || (workspace.inventoryMarks.count >= 100 && workspace.inventoryMarks[row.id] == nil))
                    }
                    VStack(alignment: .leading) {
                        Text(shortPath(row.file.url)).lineLimit(1).truncationMode(.middle).help(row.file.url.path)
                        if let peer = row.peer {
                            Text("Matched \(shortPath(peer))").font(.caption).lineLimit(1).truncationMode(.middle)
                        }
                    }
                    Spacer()
                    Text(row.file.status == .cloudOnly ? "Online only" : row.file.pinned ? "Pinned" : bytes(row.file.allocated))
                    if row.file.provider != .iCloud && row.file.suggested {
                        Button("Verify") {
                            let storage = workspace.cloud, rules = workspace.ignored
                            Task {
                                let verified = await Task.detached { storage.verifyProvider(row.file, ignoring: rules) }.value
                                workspace.maintenance.refreshGoal()
                                verification = row.file.url.lastPathComponent + (verified ? " · Online-only confirmed. Refresh totals." : " · Unconfirmed. Check Finder.")
                                if let beforeFinder, let after = workspace.maintenance.goalDisk,
                                   beforeFinder.volume != nil, beforeFinder.volume == after.volume {
                                    let delta = after.available - beforeFinder.available
                                    verification = (verification ?? "") + " Free space \(delta >= 0 ? "+" : "−")\(bytes(abs(delta))) including unrelated activity."
                                }
                            }
                        }
                    }
                    if row.file.suggested { RevealButton(url: row.file.url) }
                }
            }
            recovery
            HStack {
                Button("Measure Before Finder") {
                    beforeFinder = Disk()
                    verification = beforeFinder == nil ? "Space unavailable." : "Baseline recorded. Check sync and use Finder, then Verify."
                }.help("Record free space before changing a local download in Finder. Never delete an original.")
                Spacer()
                Button("Previous") { workspace.indexCloud(.page, page: report.page - 1, copies: report.copiesOnly) }.disabled(report.page == 0)
                Text("\(report.page + 1)/\(report.last + 1)")
                Button("Next") { workspace.indexCloud(.page, page: report.page + 1, copies: report.copiesOnly) }.disabled(report.page >= report.last)
            }
            }
        }.disabled(workspace.locked)
    }
}

private struct CloudFolderMap: View {
    let workspace: Workspace
    let report: CloudInventory

    private func navigate(_ path: String?, files: Bool = false, direct: Bool = false, page: Int = 0) {
        var next = CloudInventory.Query()
        next.mapOpen = !files
        next.mapPage = max(0, page)
        if let path {
            next.account = report.accounts.first { path == $0.id || path.hasPrefix($0.id + "/") }?.id
            next.folder = path
            next.directOnly = direct
        }
        workspace.indexCloud(.page, query: next)
    }

    private var location: String? { report.query.folder ?? report.query.account }

    private var trail: [String] {
        guard let location, let root = report.query.account else { return [] }
        var crumbs = [root]
        var path = root
        for part in location.dropFirst(root.count).split(separator: "/") {
            path += "/" + part
            crumbs.append(path)
        }
        return crumbs
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            ScrollView(.horizontal) {
                HStack {
                    Button("All Accounts") { navigate(nil) }
                    ForEach(trail, id: \.self) { path in
                        Image(systemName: "chevron.right").foregroundStyle(.secondary)
                        Button(URL(filePath: path, directoryHint: .isDirectory).lastPathComponent) { navigate(path) }
                    }
                }
            }.fixedSize(horizontal: false, vertical: true)
            Text("Local allocation by folder · file filters do not apply. Online-only originals use no local bytes in this estimate.")
                .font(.callout).foregroundStyle(.secondary)
            if report.pendingDetails > 0 {
                Button("Continue indexing \(report.pendingDetails) missing details") {
                    workspace.indexCloud(.page, query: report.query)
                }
            }
            if report.branches.isEmpty {
                ContentUnavailableView("No indexed files here", systemImage: "folder",
                                       description: Text("Go back to All Accounts or View Files to refresh metadata."))
            } else {
                let maximum = max(1,report.branches.map(\.local).max() ?? 0)
                ScrollView {
                    LazyVStack(spacing: 10) {
                        ForEach(report.branches) { branch in
                            Button {
                                navigate(branch.id, files: branch.direct, direct: branch.direct)
                            } label: {
                                branchRow(branch, maximum: maximum)
                            }.buttonStyle(.plain)
                        }
                    }
                }
            }
            HStack {
                Button("Previous folders") { navigate(location, page: report.query.mapPage-1) }.disabled(report.query.mapPage == 0)
                Button("More folders") { navigate(location, page: report.query.mapPage+1) }.disabled(!report.moreBranches)
                Spacer()
                Button("Review Folder Files") { navigate(location, files: true) }
                    .disabled(location == nil)
            }
        }
    }

    private func branchRow(_ row: CloudInventory.Branch, maximum: Int64) -> some View {
        let title = row.direct ? "Files in this folder" : URL(filePath: row.id, directoryHint: .isDirectory).lastPathComponent
        return VStack(alignment: .leading, spacing: 6) {
            HStack {
                Label(title, systemImage: row.direct ? "doc.on.doc" : "folder").font(.headline).lineLimit(1)
                Spacer()
                if let old = row.previous {
                    Text("\(row.local >= old ? "+" : "−")\(bytes(abs(row.local-old))) since previous full reading")
                        .font(.callout).foregroundStyle(.secondary)
                }
                Text(bytes(row.local)).monospacedDigit().bold()
                Image(systemName: "chevron.right")
            }
            GeometryReader { proxy in
                let scale = proxy.size.width / CGFloat(maximum)
                HStack(spacing: 0) {
                    Color.ocean.frame(width: scale * CGFloat(row.eligible))
                    Color.orange.frame(width: scale * CGFloat(row.guided))
                    Color.secondary.frame(width: scale * CGFloat(row.protected))
                }
            }.frame(height: 10).background(.secondary.opacity(0.08)).clipShape(Capsule()).accessibilityHidden(true)
            HStack {
                Text("Eligible \(bytes(row.eligible))").foregroundStyle(Color.ocean)
                Text("Check in Finder \(bytes(row.guided))").foregroundStyle(.orange)
                Text("Protected \(bytes(row.protected))")
                Spacer()
                Text("\(row.online) online only")
            }.font(.caption)
        }.padding(10).panel(10).contentShape(Rectangle())
    }
}
