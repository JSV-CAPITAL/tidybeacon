import SwiftUI
import CoveCore

struct IgnoreReview: View {
    let workspace: Workspace

    var body: some View {
        let paths = workspace.ignored.urls
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text("Protected paths").font(.title2.bold())
                Spacer()
                Button(action: choose) {
                    Label("Add Files or Folders…", systemImage: "plus")
                }.buttonStyle(.borderedProminent).disabled(workspace.locked)
            }
            Text("TidyBeacon skips these paths during file cleanup. Protecting a file also prevents its enclosing folder from being moved as a whole. Rules stay on this Mac and follow paths, so add a new rule if you rename or move something.")
                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if paths.isEmpty {
                ContentUnavailableView("Nothing on the Ignore List", systemImage: "eye.slash",
                    description: Text("Add a path here or use the eye with a slash beside a scan result."))
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(paths, id: \.self) { url in
                            HStack(spacing: 12) {
                                Image(systemName: "eye.slash").foregroundStyle(Color.ocean)
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(url.lastPathComponent).font(.headline).lineLimit(1).truncationMode(.middle)
                                    Text(shortPath(url)).foregroundStyle(.secondary).font(.callout)
                                        .textSelection(.enabled).lineLimit(2).truncationMode(.middle)
                                }.help(url.path)
                                Spacer()
                                Button("Stop Ignoring") { workspace.updateIgnoreList([url], remove: true) }
                                    .disabled(workspace.locked).accessibilityHint(url.lastPathComponent)
                                RevealButton(url: url)
                            }.padding(.vertical, 14)
                            Divider()
                        }
                    }.padding(.horizontal, 16)
                }.panel()
            }
            Text("Changing the list refreshes reviews and can clear selections. It never moves files. App updates, startup changes, permission resets and Docker pruning are separate.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }

    private func choose() {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = true
        panel.allowsMultipleSelection = true
        panel.directoryURL = home
        panel.message = "Choose files or folders in your home folder, or apps in Applications."
        panel.prompt = "Ignore"
        guard panel.runModal() == .OK else { return }
        guard panel.urls.allSatisfy({ url in
            let parts = url.pathComponents
            return (parts.starts(with: home.pathComponents) && parts.count > home.pathComponents.count)
                || (url.deletingLastPathComponent().path == "/Applications" && url.pathExtension.lowercased() == "app")
        }) else {
            workspace.error = "No paths added. Choose items inside your home folder or apps directly in Applications."
            return
        }
        workspace.updateIgnoreList(panel.urls)
    }
}

struct IgnoreButton: View {
    let workspace: Workspace
    let url: URL

    var body: some View {
        Menu {
            Button("Ignore This Item") { workspace.updateIgnoreList([url]) }
            let folder = url.deletingLastPathComponent()
            let home = FileManager.default.homeDirectoryForCurrentUser
            if folder.pathComponents.starts(with: home.pathComponents), folder.path != home.path {
                Button("Ignore Folder “\(folder.lastPathComponent)”") { workspace.updateIgnoreList([folder]) }
            }
            Divider()
            Button("Manage Ignore List…") { workspace.page = .ignored }
        } label: {
            Image(systemName: "eye.slash").frame(width: 20, height: 22)
        }
        .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
        .disabled(workspace.locked).help("Ignore this item or its folder")
        .accessibilityLabel("Ignore options for \(url.lastPathComponent)")
    }
}
