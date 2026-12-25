import SwiftUI
import CoveCore

struct CloudReview: View {
    let workspace: Workspace

    var body: some View {
        if let report = workspace.cloudReport {
            VStack(alignment: .leading, spacing: 16) {
                HStack {
                    Label(report.folder == workspace.cloud.root ? "All folders" : report.folder.lastPathComponent,
                          systemImage: "folder").font(.headline).lineLimit(1).truncationMode(.middle).help(report.folder.path)
                    Spacer()
                    Button("Change Folder…") { workspace.chooseFolder(.cloud) }.disabled(workspace.locked)
                    Button { workspace.scanCloud(report.folder) } label: {
                        Label("Rescan", systemImage: "arrow.clockwise")
                    }.disabled(workspace.locked)
                }
                if report.files.isEmpty {
                    ContentUnavailableView("No files to review", systemImage: "icloud",
                        description: Text("Choose another iCloud Drive folder. Hidden files, packages and protected locations are excluded."))
                } else {
                    CloudFiles(workspace: workspace, files: report.files)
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
                Text("Keep files in iCloud, free space on this Mac").font(.title.bold())
                Text("Review downloaded files by size. DiskCove checks sync status without opening files. Choose which local downloads to remove and get them back later in Finder.")
                    .font(.system(size: 14)).lineSpacing(4).multilineTextAlignment(.center)
                    .foregroundStyle(.secondary).frame(maxWidth: 435)
                HStack {
                    Button("Scan iCloud Drive") { workspace.scanCloud(workspace.cloud.root) }
                        .buttonStyle(.borderedProminent)
                    Button("Choose Folder…") { workspace.chooseFolder(.cloud) }
                }.controlSize(.large).padding(.top, 4).disabled(workspace.locked)
                Label("Requires iCloud Drive on this Mac", systemImage: "info.circle")
                    .foregroundStyle(.secondary).font(.callout)
            }.frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}

private struct CloudFiles: View {
    let workspace: Workspace
    let files: [CloudFile]
    @State private var query = ""
    @State private var selected = Set<URL>()
    @State private var availableOnly = false
    @State private var showDetails = false

    var body: some View {
        let eligible = files.filter(\.canRelease)
        let visible = (availableOnly ? eligible : files).filter {
            query.isEmpty || $0.url.lastPathComponent.localizedCaseInsensitiveContains(query)
        }
        let picked = eligible.filter { selected.contains($0.url) }
        HStack(spacing: 16) {
            TextField("Search files", text: $query)
            Toggle("Removable downloads only (\(eligible.count))", isOn: $availableOnly)
        }
        HStack {
            Label("\(bytes(eligible.reduce(0) { $0 + $1.allocated })) eligible on disk", systemImage: "internaldrive")
                .font(.headline)
            Spacer()
            Text("\(files.filter { $0.status == .cloudOnly }.count) cloud only · \(files.filter { $0.status == .uncertain }.count) protected or unverified")
                .foregroundStyle(.secondary).font(.callout)
            Button { showDetails.toggle() } label: { Image(systemName: "info.circle") }
                .buttonStyle(.plain).accessibilityLabel("About download eligibility")
                .popover(isPresented: $showDetails) {
                    Text("Only fully uploaded, current files that macOS marks as removable can be selected. Shared files, detected pins, sync errors and uncertain states stay protected. Check Keep Downloaded in Finder before removing anything you need offline.")
                        .fixedSize(horizontal: false, vertical: true).padding(18).frame(width: 330)
                }
        }
        if visible.isEmpty {
            ContentUnavailableView("No matching files", systemImage: "magnifyingglass",
                description: Text("Clear the search or include cloud-only and protected files."))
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
        HStack {
            VStack(alignment: .leading, spacing: 4) {
                Text("\(picked.count) selected · \(bytes(picked.reduce(0) { $0 + $1.allocated })) on disk").font(.headline)
                Text("Keep files you need offline unchecked.").foregroundStyle(.secondary)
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
                let relative = folder.pathComponents.dropFirst(workspace.cloud.root.pathComponents.count)
                Text((["iCloud Drive"] + relative).joined(separator: " / ")).foregroundStyle(.secondary).font(.callout)
                    .lineLimit(1).truncationMode(.middle)
            }.help(file.url.path)
            Spacer()
            VStack(alignment: .trailing, spacing: 4) {
                Text(bytes(file.canRelease ? file.allocated : file.size)).monospacedDigit()
                Text(file.canRelease ? "On disk" : remote ? "Cloud only" : "Check in Finder")
                    .font(.caption).foregroundStyle(.secondary)
            }
            IgnoreButton(workspace: workspace, url: file.url)
            RevealButton(url: file.url)
        }.padding(.horizontal, 16).frame(height: 60)
    }
}
