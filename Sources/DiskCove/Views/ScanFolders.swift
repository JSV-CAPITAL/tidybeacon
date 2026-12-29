import SwiftUI
import CoveCore

struct ScanFolders: View {
    let workspace: Workspace
    @State private var issue: String?
    private var settings: Maintenance { workspace.maintenance }
    private var standard: [URL] {
        ["Downloads", "Desktop", "Documents", "Movies", "Pictures"].map {
            settings.home.appending(path: $0, directoryHint: .isDirectory)
        }
    }

    var body: some View {
        @Bindable var settings = settings
        let paths = Set(standard.map(\.path))
        return VStack(alignment: .leading, spacing: 10) {
            Text("Compare files across folders").font(.headline)
            Text("Enabled file checks use these locations. Quick Cleanup also checks for old installers when Downloads is selected for Deep Scan. macOS may request access.")
                .foregroundStyle(.secondary)
            ForEach(standard, id: \.self) { url in
                Toggle(url.lastPathComponent, isOn: Binding(get: {
                    settings.folders.contains { $0.path == url.path }
                }, set: { enabled in
                    if enabled { settings.folders.append(url) }
                    else { remove(url) }
                })).toggleStyle(.checkbox)
            }
            ForEach(settings.folders.filter { !paths.contains($0.path) }, id: \.self) { url in
                HStack {
                    Label(shortPath(url), systemImage: "folder").lineLimit(1).truncationMode(.middle).help(url.path)
                    Spacer()
                    Button { remove(url) } label: { Image(systemName: "minus.circle") }
                        .accessibilityLabel("Remove \(shortPath(url)) from scan").buttonStyle(.borderless)
                }
            }
            Button("Add Folders…") {
                let panel = NSOpenPanel()
                panel.canChooseFiles = false
                panel.canChooseDirectories = true
                panel.allowsMultipleSelection = true
                panel.resolvesAliases = false
                panel.prompt = "Add to Scan"
                panel.message = "Choose folders inside your home folder. Protected locations are excluded."
                guard panel.runModal() == .OK else { return }
                issue = nil
                for url in panel.urls {
                    guard workspace.scanner.allowed(url) else {
                        issue = "Some folders couldn’t be added. Choose readable local folders outside protected locations."
                        continue
                    }
                    if !settings.folders.contains(where: { $0.path == url.path }) { settings.folders.append(url) }
                }
            }
            if let issue { Text(issue).foregroundStyle(.orange) }
            Divider()
            CopyPreference(workspace: workspace).disabled(settings.folders.isEmpty)
            Text("This choice also applies in Duplicates. Preferred folders stay outside the scan unless included above. Dates use modification time, with ties broken by path.")
                .font(.callout).foregroundStyle(.secondary)
            Toggle("Also compare similar images", isOn: $settings.compareImages)
                .disabled(settings.folders.isEmpty)
            Text("Image comparison takes longer. Photos libraries are excluded. Scheduled Smart Scans check only Downloads for personal files, and only when selected here.")
                .font(.callout).foregroundStyle(.secondary)
        }.fixedSize(horizontal: false, vertical: true).padding(2)
    }

    private func remove(_ url: URL) {
        settings.folders.removeAll { $0.path == url.path }
    }
}

struct CopyPreference: View {
    let workspace: Workspace
    private var settings: Maintenance { workspace.maintenance }
    @State private var issue: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text("Keep").foregroundStyle(.secondary)
                Menu {
                    Button("Oldest copy") { choose(.oldest) }
                    Button("Newest copy") { choose(.newest) }
                    Button("Prefer folder…") {
                        let panel = NSOpenPanel()
                        panel.canChooseFiles = false
                        panel.canChooseDirectories = true
                        panel.resolvesAliases = false
                        panel.prompt = "Prefer Folder"
                        panel.message = "Keep the oldest copy in this folder or its subfolders when available. This does not add folders to a scan."
                        guard panel.runModal() == .OK, let folder = panel.url else { return }
                        guard workspace.scanner.allowed(folder), !workspace.ignored.contains(folder) else {
                            issue = "Choose a readable local folder in your home folder outside protected or ignored locations."
                            return
                        }
                        choose(.preferred(folder))
                    }
                } label: {
                    switch settings.copySelection {
                    case .oldest: Text("Oldest copy")
                    case .newest: Text("Newest copy")
                    case .preferred: Text("Preferred folder")
                    }
                }.fixedSize().accessibilityLabel("Which duplicate to keep")
            }
            if case .preferred(let folder) = settings.copySelection {
                Text("\(shortPath(folder)) · Oldest inside, otherwise oldest overall")
                    .font(.callout).lineLimit(1).truncationMode(.middle).help(folder.path)
            }
            if let issue { Text(issue).foregroundStyle(.orange).font(.callout) }
        }
    }

    private func choose(_ selection: CopySelection) {
        issue = nil
        settings.copySelection = selection
    }
}

struct FolderCoverage: View {
    let report: SmartReport
    @State private var expanded = false

    var body: some View {
        if !report.coverage.isEmpty {
            DisclosureGroup(isExpanded: $expanded) {
                ForEach(report.coverage) { folder in
                    Divider()
                    HStack {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(shortPath(folder.id)).lineLimit(1).truncationMode(.middle).help(folder.id.path)
                            Text("\(folder.files.formatted()) files · \(folder.excluded.formatted()) excluded · \(folder.ignored.formatted()) ignored · \(folder.skipped.formatted()) skipped")
                                .foregroundStyle(.secondary).font(.callout)
                        }
                        Spacer()
                        if folder.accessDenied > 0 {
                            Text("\(folder.accessDenied) denied").font(.callout).foregroundStyle(.orange)
                        }
                        Text(folder.status).font(.callout.bold())
                    }
                }
                Text("Hidden items, app packages, repositories, links and cloud placeholders stay out of file cleanup. A skipped folder may contain more items.")
                    .font(.callout).foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading)
            } label: {
                Label("Folder coverage · \(report.coverage.count) selected", systemImage: "folder")
                    .font(.headline)
            }.padding(14).panel(12)
        }
    }
}
