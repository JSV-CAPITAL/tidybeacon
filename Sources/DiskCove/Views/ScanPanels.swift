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
        case .downloads: "See what takes up space in Downloads. Filter by file type and age, preview files and choose what to move to Trash."
        case .files: "Start with Downloads or choose a folder. Review files of at least 100 MB or last modified 90 days ago or earlier. Adjust the filters to see everything else."
        case .similar: "Find resized or lightly edited versions of local photos in a folder. Compare previews before deciding what to keep. Photos libraries and cloud placeholders are skipped."
        case .cleanup: "Look for app caches and logs at least 30 days old, and installers at least a week old in Downloads. Review browser profiles separately in Browser Cleanup."
        case .space: "Choose a folder inside your home directory. See its largest files, or save its sizes in What Grew? to compare after your next scan. Your files stay in place."
        default: "Choose a folder inside your home directory. DiskCove compares file contents byte by byte and leaves at least one copy in each group. Tags and other metadata can differ."
        }
    }
}

struct ProgressPanel: View {
    let workspace: Workspace
    var body: some View {
        VStack(spacing: 16) {
            ProgressView().controlSize(.large)
            Text(workspace.phase).font(.title2.bold())
            if workspace.count >= 0 {
                Text(workspace.moving ? "\(workspace.count.formatted()) processed" : "\(workspace.count.formatted()) checked")
                    .foregroundStyle(.secondary).monospacedDigit()
            }
            if !workspace.moving {
                Button("Cancel Scan") { workspace.cancel() }.keyboardShortcut(.cancelAction)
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
            Text(report.scope.folder.map(shortPath) ?? "\(bytes(report.groups.reduce(0) { $0 + $1.bytes })) to review")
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
