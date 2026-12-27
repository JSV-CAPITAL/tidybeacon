import SwiftUI
import CoveCore

struct StartPanel: View {
    let workspace: Workspace
    private var page: Page { workspace.page }
    var body: some View {
        VStack(spacing: 16) {
            Image(systemName: page.icon).font(.system(size: 40, weight: .medium))
                .foregroundStyle(page.color).frame(width: 88, height: 88)
                .background(page.color.opacity(0.10), in: RoundedRectangle(cornerRadius: 24))
            Text(title).font(.title.bold())
            Text(details).font(.system(size: 14)).lineSpacing(4).multilineTextAlignment(.center)
                .foregroundStyle(.secondary).frame(maxWidth: 430)
            HStack {
                if page == .files && !workspace.scanning {
                    Button("Scan Downloads") {
                        workspace.start(.files(FileManager.default.homeDirectoryForCurrentUser.appending(path: "Downloads", directoryHint: .isDirectory)))
                    }.buttonStyle(.borderedProminent)
                }
                Button {
                    if let busy = workspace.busy { workspace.page = busy }
                    else if page == .cleanup { workspace.start(.cleanup) }
                    else if page == .downloads { workspace.start(.downloads) }
                    else { workspace.chooseFolder(page) }
                } label: {
                    Text(workspace.scanning ? "View current scan" : action)
                        .padding(.horizontal, 12)
                }.buttonStyle(.borderedProminent).tint(page == .files ? .gray : .ocean)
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
        case .similar: "Find resized or lightly edited versions of local photos in a folder. Compare previews before deciding what to keep. Photos libraries and cloud placeholders are skipped."
        case .cleanup: "Look for app caches and logs at least 30 days old, and installers at least a week old in Downloads. Review browser profiles separately in Browser Privacy."
        case .space: "Choose a folder inside your home directory. Explore the storage map or save a baseline in What Grew? to compare later. Your files stay in place."
        default: "Choose a folder inside your home directory. DiskCove compares file contents byte by byte and leaves at least one copy in each group. Tags and other metadata can differ."
        }
    }
}

struct ProgressPanel: View {
    let workspace: Workspace
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var rotating = false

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
            ZStack {
                Circle().fill(Color.ocean.opacity(0.08))
                Circle().stroke(Color.ocean.opacity(0.14), lineWidth: 5)
                if !reduceMotion && workspace.moveTotal == nil {
                    Circle().trim(from: 0, to: 0.35)
                        .stroke(AngularGradient(colors: [.teal, .ocean], center: .center,
                                                startAngle: .zero, endAngle: .degrees(126)),
                                style: StrokeStyle(lineWidth: 5, lineCap: .round))
                        .rotationEffect(.degrees(rotating ? 360 : 0))
                        .animation(.linear(duration: 1.7).repeatForever(autoreverses: false), value: rotating)
                        .onAppear { rotating = true }
                        .onDisappear { rotating = false }
                }
                Image(systemName: activeStep?.symbol ?? workspace.busy?.icon ?? "gearshape")
                    .font(.system(size: 38, weight: .medium)).foregroundStyle(Color.ocean)
            }.frame(width: 104, height: 104).accessibilityHidden(true)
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
            if let activeStep {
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
                    Text(workspace.permanentlyDeleting ? "The current file will finish. Completed deletions are permanent."
                         : workspace.runningTasks ? "Stopping lets the current task finish. Completed changes stay in effect."
                         : workspace.updatingApps ? "An update in progress will finish. DiskCove won’t start another app."
                         : "Stopping lets the current item finish. Completed changes stay in effect.")
                        .foregroundStyle(.secondary).multilineTextAlignment(.center)
                    Button(workspace.permanentlyDeleting ? "Stop Deleting" : workspace.runningTasks ? "Stop After Current Item" :
                            workspace.updatingApps ? "Stop After Current App" : "Stop Cleanup") { workspace.stopOperation() }
                        .keyboardShortcut(.cancelAction).controlSize(.large)
                } else {
                    Text("Keep DiskCove open until this finishes.").foregroundStyle(.secondary)
                }
            } else {
                Text("You can switch views while this scan runs. Scanning leaves files in place.")
                    .foregroundStyle(.secondary).multilineTextAlignment(.center)
                Button("Cancel Scan") { workspace.cancel() }.keyboardShortcut(.cancelAction).controlSize(.large)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

struct ReportLine: View {
    let report: Report
    @State private var showDetails = false
    var body: some View {
        HStack(spacing: 10) {
            Text(report.roots.count > 1 ? "\(report.roots.count) folders" : report.scope.folder.map(shortPath) ?? "\(bytes(report.groups.reduce(0) { $0 + $1.bytes })) to review")
                .lineLimit(1).truncationMode(.middle).fontWeight(.medium)
            Text("·  \(report.examined.formatted()) entries checked").foregroundStyle(.secondary)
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
