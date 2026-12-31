import SwiftUI
import CoveCore

struct ScanEmblem: View {
    let symbol: String

    var body: some View {
        ZStack {
            ForEach(0..<3) { layer in
                RoundedRectangle(cornerRadius: 21)
                    .fill(layer == 2 ? Color.surface : Color.ocean.opacity(0.09))
                    .stroke(Color.ocean.opacity(0.22 + 0.16 * Double(layer)), lineWidth: 1)
                    .frame(width: 76, height: 76)
                    .rotationEffect(.degrees(Double(layer - 2) * 8))
                    .offset(x: CGFloat(layer - 2) * 6, y: CGFloat(2 - layer) * 5)
            }
            Image(systemName: symbol).font(.system(size: 33, weight: .medium)).foregroundStyle(Color.ocean)
        }
        .offset(x: 6, y: -5).frame(width: 110, height: 108).accessibilityHidden(true)
    }
}

struct StartPanel: View {
    let workspace: Workspace
    private var page: Page { workspace.page }
    var body: some View {
        VStack(spacing: 16) {
            ScanEmblem(symbol: page.icon)
            Text(title).font(.title.bold())
            Text(details).font(.system(size: 14)).lineSpacing(4).multilineTextAlignment(.center)
                .foregroundStyle(.secondary).frame(maxWidth: 430)
            HStack {
                if page == .similar && !workspace.scanning {
                    Button("Apple Photos…") { workspace.page = .photos }
                }
                if page == .files && !workspace.scanning {
                    Button("Scan Downloads") {
                        workspace.start(.files(FileManager.default.homeDirectoryForCurrentUser.appending(path: "Downloads", directoryHint: .isDirectory)))
                    }.buttonStyle(.bordered)
                }
                Button {
                    if let busy = workspace.busy { workspace.page = busy }
                    else if page == .cleanup { workspace.start(.cleanup) }
                    else if page == .downloads { workspace.start(.downloads) }
                    else { workspace.chooseFolder(page) }
                } label: {
                    Text(workspace.scanning ? "View current scan" : action)
                        .padding(.horizontal, 12)
                }.buttonStyle(BeaconButton())
            }.controlSize(.large).padding(.top, 4)
            Label("Scans run locally on this Mac", systemImage: "lock")
                .foregroundStyle(.secondary).font(.callout)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
    private var action: String {
        switch page {
        case .cleanup: "Scan for clutter"
        case .downloads: "Scan Downloads"
        default: "Choose Folder…"
        }
    }
    private var title: String {
        switch page {
        case .downloads: "Sort through your downloads"
        case .cleanup: "Find old files to review"
        case .space: "Explore a folder"
        case .files: "Find large or forgotten files"
        case .similar: "Compare similar images"
        default: "Find matching files"
        }
    }
    private var details: String {
        switch page {
        case .downloads: "See what takes up space in Downloads. Group by type or source app, filter by age, preview files and choose what to move to Trash."
        case .files: "Start with Downloads or choose a folder. Combine size, file type and age to find large files you rarely use. Switch to Last Used to check Spotlight dates."
        case .similar: "Compare photos and screenshots in a local folder. See which version looks sharper or has more pixels. Use Apple Photos for a separate library scan."
        case .cleanup: "Look for app caches and logs at least 30 days old, and installers at least a week old in Downloads. Review browser profiles separately in Browser Privacy."
        case .space: "Choose a folder inside your home directory. Explore the storage map or save a baseline in What Grew? to compare later. Your files stay in place."
        default: "Choose a folder inside your home directory. TidyBeacon compares file contents byte by byte and leaves at least one copy in each group. Tags and other metadata can differ."
        }
    }
}

private struct UpdateProgress: View {
    let run: UpdateRun

    var body: some View {
        ScrollViewReader { scroll in
            ScrollView {
                LazyVStack(spacing: 12) {
                    ForEach(run.queue.items) { item in
                        HStack {
                            Text(item.name).bold().lineLimit(1)
                            Text("\(item.installed) → \(item.latest)").foregroundStyle(.secondary)
                            Spacer()
                            if let result = run.results[item.id] {
                                if let reason = result.updateSkip {
                                    Text(reason).foregroundStyle(.secondary)
                                } else if result.failed {
                                    Label("Needs review", systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                                } else {
                                    Label("Verified", systemImage: "checkmark.circle").foregroundStyle(.green)
                                }
                            } else if run.current == item.id {
                                ProgressView().controlSize(.small).accessibilityLabel("Updating \(item.name)")
                            } else {
                                Text("Queued").foregroundStyle(.secondary)
                            }
                        }.accessibilityElement(children: .combine)
                    }
                }
            }.onChange(of: run.current) { _, id in
                if let id { scroll.scrollTo(id, anchor: .center) }
            }
        }.frame(width: 470, height: CGFloat(min(4, run.queue.items.count)) * 34).padding().panel(16)
    }
}

private struct LiveSpaceMap: View {
    let reading: SpaceProgress

    private func tint(_ category: SpaceCategory) -> Color {
        switch category {
        case .applications: .blue
        case .developer: .purple
        case .documents: .ocean
        case .media: .orange
        case .caches: .pink
        case .models: .indigo
        case .cloud: .cyan
        case .other: .gray
        }
    }

    private var rows: [SpaceCategory] {
        SpaceCategory.allCases.filter { reading.categories[$0] != nil }.sorted {
            reading.categories[$0, default: 0] > reading.categories[$1, default: 0]
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack {
                Text("Measured so far").font(.headline)
                Spacer()
                Text("\(reading.files.formatted()) \(reading.files == 1 ? "file" : "files") · \(bytes(reading.measured))").monospacedDigit()
            }
            GeometryReader { area in
                HStack(spacing: 0) {
                    ForEach(rows, id: \.self) { category in
                        tint(category).frame(width: area.size.width * CGFloat(reading.categories[category, default: 0]) /
                                            CGFloat(max(reading.measured, 1)))
                    }
                }.clipShape(Capsule())
            }.frame(height: 12).accessibilityHidden(true)
            LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 5) {
                ForEach(rows, id: \.self) { category in
                    HStack(spacing: 5) {
                        Circle().fill(tint(category)).frame(width: 8, height: 8)
                        Text(category.rawValue)
                        Spacer()
                        Text(bytes(reading.categories[category, default: 0])).monospacedDigit()
                    }.accessibilityElement(children: .combine)
                }
            }.font(.callout)
            Text("Partial map · \(reading.skipped.formatted()) skipped so far · Review after the scan finishes.")
                .font(.callout).foregroundStyle(.secondary)
        }.frame(maxWidth: 520).padding(16).panel(16)
    }
}

private struct CompletedChecks: View {
    let checks: [CareCheck]

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Scan in progress · \(checks.count) reported").font(.headline)
            ScrollView {
                VStack(spacing: 7) {
                    ForEach(checks) { check in
                        HStack {
                            Image(systemName: check.category.symbol).foregroundStyle(Color.ocean)
                            Text(check.title)
                            Spacer()
                            if check.status == .unavailable {
                                Text("Unavailable").foregroundStyle(.secondary)
                            } else {
                                if check.status == .partial { Text("Partial").foregroundStyle(.orange) }
                                Text(check.count.formatted()).monospacedDigit()
                                if let amount = check.bytes { Text("· \(bytes(amount))").monospacedDigit() }
                            }
                        }.accessibilityElement(children: .combine).help(check.detail)
                    }
                }
            }.frame(height: 90).defaultScrollAnchor(.bottom)
            Text("Findings may overlap. Review the final results before choosing any actions.")
                .foregroundStyle(.secondary).font(.callout)
        }.frame(maxWidth: 510).padding(16).panel(16)
    }
}

private struct DeepProgress: View {
    let workspace: Workspace
    let active: CareCategory?
    @State private var details: CareCategory?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 8) {
                ForEach(CareCategory.allCases) { category in progressButton(category) }
            }
            ReviewCounter(workspace: workspace)
            Text(workspace.resumeNotice ?? "Mark items while other checks finish. Final results drop overlaps and recheck your choices. You’ll confirm before anything moves.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            ScrollView {
                // Only rows are lazy. A second estimating stack can move the paging
                // button underneath a pending click as the user reaches the bottom.
                VStack(alignment: .leading, spacing: 8) {
                    if workspace.previewGroups.isEmpty {
                        Text("Eligible caches, logs, installers, Xcode outputs and extra copies appear as checks finish. Choose a category above to check coverage.")
                            .foregroundStyle(.secondary).padding()
                    }
                    ForEach(workspace.previewGroups, id: \.id) { group in
                        PreviewCategory(workspace: workspace, group: group)
                    }
                }.padding(1)
                .onGeometryChange(for: Int.self) { proxy in
                    Int(proxy.frame(in: .scrollView).minY / 24)
                } action: { offset in
                    if offset != 0 { workspace.interactingWithPreview() }
                }
            }.disabled(workspace.recheckingPreview || workspace.stoppingSmartScan)
        }.frame(maxWidth: 780)
    }

    private func progressButton(_ category: CareCategory) -> some View {
        let tools = CareTool.allCases.filter { $0.category == category && workspace.deepChecks.contains($0) }
        let reports = tools.compactMap { tool in workspace.previewChecks.first { $0.id == tool } }
        let limited = reports.contains { $0.status == .partial || $0.status == .unavailable }
        let progress = tools.isEmpty ? "Off" : "\(reports.count) of \(tools.count)"
        let symbol = tools.isEmpty ? "minus.circle" : limited ? "exclamationmark.triangle"
            : reports.count == tools.count ? "checkmark.circle" : category.symbol
        let tint: Color = limited ? .orange : category == active || reports.count == tools.count ? .ocean : .secondary
        return Button { details = category } label: {
            VStack(spacing: 6) {
                Text(category.rawValue).font(.callout.weight(.semibold))
                Label(progress, systemImage: symbol).monospacedDigit().foregroundStyle(tools.isEmpty ? Color.secondary : tint)
            }.frame(maxWidth: .infinity).padding(.vertical, 10).panel(12).contentShape(Rectangle())
        }.buttonStyle(.plain).disabled(tools.isEmpty).accessibilityHint("Show checks and any coverage gaps")
            .accessibilityValue(limited ? "Incomplete coverage" : progress)
            .popover(isPresented: Binding(get: { details == category }, set: { if !$0 { details = nil } })) {
                checks(tools, reports)
            }
    }

    private func checks(_ tools: [CareTool], _ reports: [CareCheck]) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            ForEach(tools, id: \.self) { tool in
                if let check = reports.first(where: { $0.id == tool }) {
                    let status = check.status == .unavailable ? "Unavailable" : check.status == .partial ? "Partial" : "Checked"
                    Text("\(check.title) · \(status)").font(.headline)
                        .foregroundStyle(check.status == .complete ? Color.primary : .orange)
                    if check.status != .unavailable {
                        Text("\(check.count.formatted()) \(check.count == 1 ? "finding" : "findings")" + (check.bytes.map { " · " + bytes($0) } ?? ""))
                    }
                    Text(check.detail).font(.callout).foregroundStyle(.secondary)
                } else {
                    Text("\(tool.rawValue) · Pending").foregroundStyle(.secondary)
                }
            }
        }.frame(width: 320, alignment: .leading).fixedSize(horizontal: false, vertical: true).padding()
    }
}

private struct ReviewCounter: View {
    let workspace: Workspace

    var body: some View {
        HStack {
            Text("Early review").font(.title3.bold())
            Button("Search & Sort…") {
                workspace.openCareFiles(early: true)
            }.disabled(workspace.previewGroups.isEmpty || workspace.stoppingSmartScan || workspace.recheckingPreview)
                .help("Search results as they arrive. Opening this review does not pause the scan.")
            Spacer()
            let selection = workspace.previewSelection
            Text("\(selection.count.formatted()) marked · \(bytes(selection.bytes))").monospacedDigit()
            Button("Clear") { workspace.clearPreview() }.disabled(workspace.previewSelection.count == 0 || workspace.recheckingPreview || workspace.stoppingSmartScan)
        }
    }
}

private struct PreviewCategory: View {
    let workspace: Workspace
    let group: Workspace.PreviewGroup

    var body: some View {
        Button {
            workspace.interactingWithPreview()
            group.expanded.toggle()
        } label: {
            HStack {
                Image(systemName: group.expanded ? "chevron.down" : "chevron.right").frame(width: 14)
                Text(group.id.rawValue).font(.headline)
                Spacer()
                Text("\(group.count.formatted()) · \(bytes(group.bytes))").monospacedDigit()
            }.padding(14).panel(12).contentShape(Rectangle())
        }.buttonStyle(.plain).accessibilityHint("Show or hide individual items")
        if group.expanded {
            Text(group.id.reason).font(.callout).foregroundStyle(.secondary)
            PreviewRows(workspace: workspace, group: group)
                .onGeometryChange(for: Bool.self) { proxy in
                    guard let viewport = proxy.bounds(of: .scrollView) else { return true }
                    return viewport.intersects(CGRect(origin: .zero, size: proxy.size))
                } action: { group.onScreen = $0 }
            if group.count > group.visibleCount {
                let page = group.shown
                let next = group.pages[page].items.count
                Button("Show \(next) more · \(group.visibleCount) of \(group.count) shown") {
                    workspace.interactingWithPreview()
                    group.showNext(after: page)
                }
            }
        }
    }
}

// The page count and size label may change many times while these rows stay put.
private struct PreviewRows: View {
    let workspace: Workspace
    let group: Workspace.PreviewGroup

    var body: some View {
        LazyVStack(alignment: .leading, spacing: 8) {
            ForEach(0..<group.shown, id: \.self) { index in
                let page = group.pages[index]
                // Immutable pages give the lazy stack one row per index, including each header.
                let first = index * (SmartCleanup.Section.pageSize + 1)
                ForEach(first...(first + page.items.count), id: \.self) { row in
                    VStack(alignment: .leading) {
                        if row == first {
                            PreviewPageControls(workspace: workspace, group: group, index: index)
                        } else {
                            EarlyChoice(workspace: workspace, section: page, item: page.items[row - first - 1])
                        }
                    }
                }
            }
        }
    }
}

private struct PreviewPageControls: View {
    let workspace: Workspace
    let group: Workspace.PreviewGroup
    let index: Int

    var body: some View {
        let items = group.pages[index].items
        let selection = workspace.previewSelection
        let marked = items.count { selection[$0.url] != nil }
        HStack {
            Text("Page \(index + 1) · \(marked) of \(items.count) marked")
                .font(.callout).foregroundStyle(.secondary).monospacedDigit()
            Spacer()
            Button("Mark Page") {
                workspace.setPreviewPage(index, in: group, selection: selection, selected: true)
            }
            .disabled(marked == items.count)
            .accessibilityIdentifier("preview.mark.\(index)")
            .accessibilityLabel("Mark page \(index + 1) of \(group.id.rawValue)")
            Button("Unmark Page") {
                workspace.setPreviewPage(index, in: group, selection: selection, selected: false)
            }
            .disabled(marked == 0)
            .accessibilityIdentifier("preview.unmark.\(index)")
            .accessibilityLabel("Unmark page \(index + 1) of \(group.id.rawValue)")
        }
        .buttonStyle(.link)
        .padding(.horizontal, 12)
    }
}

private struct EarlyChoice: View {
    let workspace: Workspace
    let section: SmartCleanup.Section
    let item: SmartCleanup.Entry

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack {
                let selection = workspace.previewSelection
                Toggle(isOn: Binding(get: { selection[item.url] != nil }, set: { checked in
                    // Discard delayed writes after Clear, revalidation or a new scan.
                    guard selection === workspace.previewSelection else { return }
                    workspace.setPreview(item, selected: checked)
                })) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(item.title).fontWeight(.medium)
                        Text(shortPath(item.url)).font(.callout).foregroundStyle(.secondary)
                    }.lineLimit(1).truncationMode(.middle).help(item.url.path)
                }.toggleStyle(.checkbox)
                Spacer()
                Text(bytes(item.bytes)).monospacedDigit()
                InsightButton(url: item.url) { section.insight(for: item) }
                RevealButton(url: item.url)
            }
            if let keeper = item.keeper {
                HStack {
                    Text("Keeping \(shortPath(keeper.url))")
                        .font(.callout).foregroundStyle(.secondary).textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer()
                    RevealButton(url: keeper.url).accessibilityLabel("Reveal retained copy")
                }.padding(.leading, 22)
            }
        }.padding(.horizontal, 12)
    }
}

private struct ScanCount: View {
    let workspace: Workspace

    var body: some View {
        VStack(spacing: 9) {
            Text(workspace.phase).font(.title.bold()).multilineTextAlignment(.center)
                .lineLimit(3).truncationMode(.middle)
            HStack(spacing: 16) {
                if let started = workspace.startedAt {
                    Label { Text(started, style: .timer).fixedSize() } icon: { Image(systemName: "timer") }
                        .accessibilityLabel("Elapsed time \(Text(started, style: .timer))")
                }
                if let total = workspace.moveTotal, workspace.moving && workspace.count >= 0 {
                    Text("\(workspace.count.formatted()) of \(total.formatted()) processed")
                } else if workspace.count > 0 && !workspace.moving {
                    Text(workspace.phase == "Scanning with ClamAV" ? "\(workspace.count.formatted()) queued" : "\(workspace.count.formatted()) checked")
                }
            }.monospacedDigit().foregroundStyle(.secondary)
        }
    }
}

private struct FileUseProgress: View {
    let probe: FileUseChecks.Probe

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { _ in
            let pressure = FileUseChecks.pressure
            VStack(spacing: 8) {
                Label("Checking file use", systemImage: "doc.text.magnifyingglass").font(.headline)
                Text(verbatim: probe.name).lineLimit(1).truncationMode(.middle).privacySensitive()
                Text("\(probe.elapsedSeconds) s elapsed · \(FileUseChecks.timeoutSeconds) s check limit")
                    .monospacedDigit().foregroundStyle(.secondary)
                if let warning = pressure.warning {
                    Label(warning, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                } else if pressure.busy == nil || pressure.filePercent == nil {
                    Text("Some system pressure readings are unavailable.").foregroundStyle(.secondary)
                }
            }
            .font(.callout).multilineTextAlignment(.center)
            .frame(maxWidth: 440, minHeight: 128).padding(14).panel(12)
        }
    }
}

struct ProgressPanel: View {
    let workspace: Workspace
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var scanGuidance: String {
        if workspace.cloudPausable {
            if workspace.stoppingSmartScan { return "Closing cloud checks safely…" }
            if workspace.deepWaiting { return "Paused. Keep the app open to resume this inventory or comparison." }
            if workspace.deepPaused { return "Pausing at the next safe checkpoint…" }
            return "Local inventory and comparisons only. Online-only contents stay offline."
        }
        if workspace.stoppingSmartScan { return "Finishing active checks safely. Early marks stay in memory until you quit." }
        if workspace.deepPaused {
            if workspace.recheckingPreview { return "Rechecking marked files before resuming…" }
            return workspace.deepWaiting ? "Paused. Keep TidyBeacon open to resume with these choices."
                : "Pausing at the next checkpoint. The current request may need to finish."
        }
        if workspace.deepLimited { return "Slowing down while your Mac is busy or conserving power. All selected checks still run." }
        return "You can switch views while this scan runs. Scanning leaves files in place."
    }

    private var activeStep: CareCategory? {
        guard workspace.busy == .overview else { return nil }
        switch workspace.phase {
        case Kind.caches.rawValue, Kind.logs.rawValue, Kind.installers.rawValue: return .cleanup
        case "Scanning with ClamAV", "Checking scope": return .protection
        case "Reading selected folders", "Comparing images", "Reading Downloads", "Comparing file contents", "Checking Xcode build folders": return .storage
        default: return CareTool(rawValue: workspace.phase)?.category
        }
    }

    var body: some View {
        VStack(spacing: 21) {
            if let probe = workspace.activeProbe {
                FileUseProgress(probe: probe)
            } else if let run = workspace.updateRun {
                UpdateProgress(run: run)
            } else if !workspace.deepChecks.isEmpty {
                DeepProgress(workspace: workspace, active: activeStep)
            } else if let reading = workspace.previewSpace {
                LiveSpaceMap(reading: reading)
            } else if !workspace.previewChecks.isEmpty {
                CompletedChecks(checks: workspace.previewChecks)
            } else {
                BeaconScene(scanning: !reduceMotion && workspace.moveTotal == nil)
                    .frame(width: 288, height: 158)
                    .background(Color.ink, in: RoundedRectangle(cornerRadius: 20))
                    .clipShape(RoundedRectangle(cornerRadius: 20))
            }
            if workspace.stoppingSmartScan {
                Label("Stopping scan…", systemImage: "stop.circle").font(.headline).accessibilityAddTraits(.updatesFrequently)
            } else {
                ScanCount(workspace: workspace)
            }
            if workspace.deepChecks.isEmpty, let activeStep {
                HStack(spacing: 16) {
                    ForEach(CareCategory.allCases) { step in
                        Label(step.rawValue, systemImage: step.symbol)
                            .foregroundStyle(activeStep == step ? Color.ocean : .secondary)
                            .accessibilityAddTraits(activeStep == step ? .isSelected : [])
                    }
                }.font(.callout.weight(.semibold)).padding(14).panel(12)
                    .animation(reduceMotion ? nil : .easeInOut(duration: 0.2), value: activeStep)
            }
            if workspace.moving {
                if let total = workspace.moveTotal, total > 0, workspace.count >= 0 {
                    ProgressView(value: Double(workspace.count), total: Double(total)).frame(maxWidth: 360)
                    if let start = workspace.startedAt, workspace.operationStop != nil,
                       let seconds = CleanupOutcome.remaining(total: total, processed: workspace.count, elapsed: Date().timeIntervalSince(start)) {
                        let estimate = Duration.seconds(seconds).formatted(.units(allowed: [.hours, .minutes, .seconds],
                                                                                  width: .abbreviated, maximumUnitCount: 2))
                        Text("About \(estimate) remaining at this pace")
                            .font(.callout).foregroundStyle(.secondary).monospacedDigit()
                    }
                }
                if workspace.operationStop != nil {
                    Text(workspace.canPauseCleanup ? "Completed moves stay in Trash. Review untouched items in Activity before continuing."
                         : workspace.checkingFileUse ? "Stopping cancels the check. Completed changes stay in effect."
                         : workspace.permanentlyDeleting ? "The current file will finish. Completed deletions are permanent."
                         : workspace.runningTasks ? "Stopping lets the current task finish. Completed changes stay in effect."
                         : workspace.updatingApps ? "An update in progress will finish. TidyBeacon won’t start another app."
                         : "Stopping lets the current item finish. Completed changes stay in effect.")
                        .foregroundStyle(.secondary).multilineTextAlignment(.center)
                    Button(workspace.canPauseCleanup ? "Pause Cleanup" : workspace.checkingFileUse ? "Stop Checking" :
                            workspace.permanentlyDeleting ? "Stop Deleting" : workspace.runningTasks ? "Stop After Current Item" :
                            workspace.updatingApps ? "Stop After Current App" : "Stop Cleanup") { workspace.stopOperation() }
                        .keyboardShortcut(.cancelAction).controlSize(.large)
                } else {
                    Text("Keep TidyBeacon open until this finishes.").foregroundStyle(.secondary)
                }
            } else {
                Text(scanGuidance)
                    .foregroundStyle(.secondary).multilineTextAlignment(.center)
                    .lineLimit(2, reservesSpace: true)
                if workspace.manualScanID != nil {
                    if let saved = workspace.maintenance.protection.checkpoint {
                        Text("Last saved batch · \(saved.checked.formatted()) checked · \(saved.alerts) flagged · \(saved.skipped.formatted()) skipped")
                            .monospacedDigit().foregroundStyle(saved.alerts > 0 ? Color.orange : Color.secondary)
                    }
                    Text("Pause keeps completed batches. Resume repeats the unfinished batch.")
                        .font(.callout).foregroundStyle(.secondary)
                }
                ScanActions(workspace: workspace)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

private struct ScanActions: View {
    let workspace: Workspace
    var body: some View {
        HStack {
            if workspace.cloudPausable {
                Button(workspace.deepWaiting ? "Resume" : workspace.deepPaused ? "Pausing…" : "Pause") {
                    workspace.toggleCloudPause()
                }.disabled(workspace.deepPaused && !workspace.deepWaiting)
            }
            if !workspace.deepChecks.isEmpty {
                ScanPauseButton(workspace: workspace)
            }
            if workspace.continuingDeepScan {
                Button("Stop & Review Quick Results") { workspace.reviewQuickResults() }
                    .help("Stop Deep Scan and return to your Quick Scan selections. Continue later with a fresh scan.")
            }
            Button(workspace.manualScanID != nil ? "Pause Scan" : workspace.stoppingSmartScan
                   ? "Stopping…" : workspace.busy == .overview ? "Stop Scan" : "Cancel Scan") {
                #if DEBUG
                workspace.stopPressed = .now
                #endif
                workspace.cancel()
            }
                .frame(minWidth: 110)
                .keyboardShortcut(.cancelAction)
        }.controlSize(.large).disabled(workspace.stoppingSmartScan)
    }
}

struct ReportLine: View {
    let report: Report
    @State private var showDetails = false
    private var title: String {
        if report.targetedRescan { return "Skipped paths only" }
        if report.roots.count > 1 { return "\(report.roots.count) folders" }
        return report.scope.folder.map(shortPath) ?? "\(bytes(report.groups.reduce(0) { $0 + $1.bytes })) to review"
    }

    var body: some View {
        HStack(spacing: 10) {
            Text(title)
                .lineLimit(1).truncationMode(.middle).fontWeight(.medium)
            Text("·  \(report.examined.formatted()) \(report.examined == 1 ? "entry" : "entries") checked").foregroundStyle(.secondary)
            if report.ignored > 0 {
                Label("\(report.ignored.formatted()) ignored", systemImage: "eye.slash")
                    .foregroundStyle(.secondary).help("Files and folders excluded by your Ignore List")
            }
            Spacer()
            Button { showDetails.toggle() } label: {
                Label(report.skipped == 0 ? "Scan details" : "\(report.skipped.formatted()) skipped",
                      systemImage: report.skipped == 0 ? "info.circle" : "exclamationmark.triangle")
            }
            .popover(isPresented: $showDetails) {
                VStack(alignment: .leading, spacing: 10) {
                    Text("Scan details").font(.headline)
                    Text(report.date.formatted())
                    if report.targetedRescan {
                        Text("Only the requested paths were checked again. Review each file before selecting it. Rescan the folder for a complete inventory.")
                    }
                    if report.roots.count > 1 {
                        ScrollView {
                            VStack(alignment: .leading) {
                                ForEach(report.roots, id: \.self) { Text(shortPath($0)).textSelection(.enabled) }
                            }.frame(maxWidth: .infinity, alignment: .leading)
                        }.frame(maxHeight: 90)
                    }
                    Text("Sizes reflect allocated blocks. Shared storage can make actual savings smaller. Hidden files, links, packages, Git repositories and cloud placeholders are excluded.")
                    if report.skipped > 0 {
                        Text("Skipped entries · \(report.skipped)").fontWeight(.semibold)
                        if case .similar = report.scope {
                            Text("Low-detail, oversized, damaged and multi-frame images may be skipped.")
                        }
                        ScrollView {
                            Text(report.issues.joined(separator: "\n")).textSelection(.enabled)
                        }.frame(maxHeight: 170)
                    }
                }.padding(18).frame(width: 360)
            }
        }
    }
}

// Keep the control independent of frequently changing progress text and counters.
private struct ScanPauseButton: View {
    let workspace: Workspace
    var body: some View {
        let state = workspace.scanControl
        Button(state == .scanning ? "Pause Deep Scan" : state.rawValue) {
            #if DEBUG
            workspace.pausePressed = .now
            #endif
            guard state == workspace.scanControl else { return }
            workspace.toggleDeepPause()
        }
        .frame(minWidth: 164)
        .disabled(state != .paused && state != .scanning)
        .accessibilityAddTraits(.updatesFrequently)
    }
}
