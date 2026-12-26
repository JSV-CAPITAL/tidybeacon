import SwiftUI
import CoveCore

struct CloudReview: View {
    let workspace: Workspace

    var body: some View {
        if let report = workspace.cloudReport {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    if let folder = report.folder {
                        Label(folder == workspace.cloud.root ? "iCloud Drive" : folder.lastPathComponent, systemImage: "folder")
                            .font(.headline).lineLimit(1).truncationMode(.middle).help(folder.path)
                    } else {
                        Label("\(report.files.count.formatted()) files measured", systemImage: "icloud").font(.headline)
                    }
                    Spacer()
                    if report.folder != nil {
                        Button("Scan All") { workspace.scanCloud() }.disabled(workspace.locked)
                    }
                    choose
                    Button { workspace.scanCloud(report.folder) } label: {
                        Label("Rescan", systemImage: "arrow.clockwise")
                    }.disabled(workspace.locked)
                }
                if report.files.isEmpty {
                    ContentUnavailableView("No files to review", systemImage: "icloud",
                        description: Text("Check that a supported drive appears in Finder and macOS allows access. Hidden items, packages, protected and online-only folders are excluded."))
                } else {
                    CloudFiles(workspace: workspace, report: report)
                }
                if report.skipped > 0 {
                    Text("\(report.skipped.formatted()) protected, unsupported or inaccessible entries skipped.")
                        .font(.callout).foregroundStyle(.secondary)
                }
            }
        } else {
            VStack(spacing: 16) {
                Image(systemName: "icloud").font(.system(size: 40, weight: .medium))
                    .foregroundStyle(Color.ocean).frame(width: 88, height: 88)
                    .background(Color.ocean.opacity(0.10), in: RoundedRectangle(cornerRadius: 24))
                Text("See which cloud files use local storage").font(.title.bold())
                Text("Compare iCloud Drive, Google Drive, Dropbox and OneDrive on this Mac. DiskCove reads file details without opening files or requesting downloads. macOS may ask for access.")
                    .font(.system(size: 14)).lineSpacing(4).multilineTextAlignment(.center)
                    .foregroundStyle(.secondary).frame(maxWidth: 435)
                HStack {
                    Button("Scan Cloud Storage") { workspace.scanCloud() }
                        .buttonStyle(.borderedProminent)
                    choose
                }.controlSize(.large).padding(.top, 4).disabled(workspace.locked)
                Label("Review iCloud downloads here. Manage other providers in Finder.", systemImage: "info.circle")
                    .foregroundStyle(.secondary).font(.callout)
            }.frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private var choose: some View {
        Button("Choose Folder…") { workspace.chooseFolder(.cloud) }.disabled(workspace.locked)
    }
}

private struct CloudFiles: View {
    let workspace: Workspace
    let report: CloudReport
    @State private var query = ""
    @State private var selected = Set<URL>()
    @State private var provider: CloudProvider?
    @State private var filter = CloudReport.Filter.all
    @State private var showDetails = false

    private var visibleFiles: [CloudFile] {
        let files = report.files.filter {
            (provider == nil || provider == $0.provider) && report.matches($0, filter: filter)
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
        let visible = visibleFiles
        HStack(spacing: 8) {
            if report.providers.count > 1 { card(nil, report.total) }
            ForEach(CloudProvider.allCases, id: \.self) { client in
                if let totals = report.providers[client] { card(client, totals) }
            }
        }
        HStack {
            TextField("Search files", text: $query)
            Picker("Show", selection: $filter) {
                ForEach(CloudReport.Filter.allCases, id: \.self) { choice in
                    if choice != .eligible || (report.providers[.iCloud] != nil && (provider == nil || provider == .iCloud)) {
                        Text(choice.rawValue).tag(choice)
                    }
                }
            }.fixedSize()
            let totals = provider.flatMap { report.providers[$0] } ?? report.total
            Text("\(totals.online.formatted()) cloud only · \(totals.protected.formatted()) protected")
                .font(.callout).foregroundStyle(.secondary).fixedSize()
            Button { showDetails.toggle() } label: { Image(systemName: "info.circle") }
                .buttonStyle(.plain).accessibilityLabel("About download eligibility")
                .popover(isPresented: $showDetails) {
                    Text("Local counts allocated blocks. Total adds the full file sizes visible in this scan. Actual disk savings can vary.\n\nOnly fully uploaded, current iCloud files marked removable can be selected. Shared files, detected pins, sync errors and uncertain states stay protected. Check Keep Downloaded in Finder before removing anything you need offline.")
                        .fixedSize(horizontal: false, vertical: true).padding(18).frame(width: 330)
                }
        }
        Text(guidance).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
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
        if report.providers[.iCloud] != nil {
            selection(visible)
        }
    }

    private var guidance: String {
        if filter == .copies { return "These local files share a name and full file size with another scanned file. Contents can differ." }
        let client = report.providers.count == 1 ? report.providers.keys.first : provider
        switch client {
        case .google: return "Check sync in Google Drive, then use Finder to review offline availability. Deleting a file can remove it everywhere."
        case .dropbox: return "After sync finishes, right-click in Finder and choose Make online-only if available. Avoid Delete."
        case .oneDrive: return "After sync finishes, right-click in Finder and choose Free up space if available. Avoid Delete."
        case .iCloud: return "Check Keep Downloaded in Finder. Leave files you need offline unchecked."
        case nil: return "Select a drive to review it. Only verified iCloud downloads can be removed here."
        }
    }

    private func card(_ client: CloudProvider?, _ totals: CloudTotals) -> some View {
        let active = provider == client || report.providers.count == 1
        return Button {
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
                } else {
                    Text("\(bytes(report.total.eligible)) eligible across this scan").foregroundStyle(.secondary)
                }
            }
            Spacer()
            Button("Clear") { selected.removeAll() }.disabled(selected.isEmpty)
            Button("Review Downloads…") {
                workspace.toolRequest = ToolRequest(action: .cloud(picked))
            }.buttonStyle(.borderedProminent).controlSize(.large).disabled(picked.isEmpty || workspace.locked)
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
                Text(file.canRelease ? "Removable" : remote ? "Cloud only" : "Check in Finder")
                    .font(.caption).foregroundStyle(.secondary)
            }
            VStack(alignment: .trailing, spacing: 4) {
                Text("\(bytes(file.allocated)) local")
                Text("\(bytes(file.size)) total").font(.caption).foregroundStyle(.secondary)
            }.monospacedDigit().frame(minWidth: 92, alignment: .trailing)
            IgnoreButton(workspace: workspace, url: file.url)
            RevealButton(url: file.url)
        }.padding(.horizontal, 16).frame(height: 60)
    }
}
