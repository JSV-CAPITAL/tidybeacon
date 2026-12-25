import SwiftUI
import CoveCore

struct Uninstaller: View {
    let workspace: Workspace
    @State private var selected: InstalledApp?
    @State private var search = ""
    @State private var revision = 0

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            if let selected {
                Button { self.selected = nil } label: {
                    Label("All Applications", systemImage: "chevron.left")
                }.keyboardShortcut("[", modifiers: .command)
                Inspection(title: "Inspecting \(selected.name)…", load: { [apps = workspace.applications, ignored = workspace.ignored] in
                    try apps.prepare(selected, ignoring: ignored)
                }) { app in
                    AppReview(workspace: workspace, app: app)
                }
            } else {
                HStack {
                    Text("Applications").font(.title2.bold())
                    Spacer()
                    TextField("Search name or bundle ID", text: $search)
                        .textFieldStyle(.roundedBorder).frame(width: 220)
                    Button { revision += 1 } label: { Label("Refresh", systemImage: "arrow.clockwise") }
                }
                Text("Third-party apps in /Applications and ~/Applications. Select one to inspect its size and related files.")
                    .foregroundStyle(.secondary)
                Inspection(title: "Reading installed applications…", load: { [apps = workspace.applications] in
                    try apps.scan()
                }) { result in
                    let visible = result.apps.filter {
                        search.isEmpty || $0.name.localizedCaseInsensitiveContains(search)
                            || $0.bundleID.localizedCaseInsensitiveContains(search)
                    }
                    if visible.isEmpty {
                        ContentUnavailableView(search.isEmpty ? "No supported applications" : "No matching apps",
                                               systemImage: "square.grid.2x2")
                    } else {
                        ScrollView {
                            LazyVStack(spacing: 0) {
                                ForEach(visible) { app in
                                    Button { selected = app } label: {
                                        HStack(spacing: 14) {
                                            AppTitle(app: app)
                                            Spacer()
                                            if workspace.ignored.overlaps(app.url) {
                                                Text("Ignored").foregroundStyle(.secondary)
                                            } else if app.blocked != nil {
                                                Image(systemName: "lock").accessibilityLabel("Restricted")
                                            } else if appIsRunning(app.bundleID) {
                                                Text("Running").foregroundStyle(.secondary)
                                            }
                                            Image(systemName: "chevron.right").foregroundStyle(.tertiary)
                                        }.padding(.horizontal, 16).frame(height: 65).contentShape(Rectangle())
                                    }.buttonStyle(.plain)
                                    Divider().padding(.leading, 65)
                                }
                            }
                        }.panel().clipShape(RoundedRectangle(cornerRadius: 16))
                    }
                    Text("\(visible.count.formatted()) shown  ·  \(result.skipped.formatted()) skipped")
                        .font(.callout).foregroundStyle(.secondary)
                }.id(revision)
            }
        }
    }
}

struct AppTitle: View {
    let app: InstalledApp
    var body: some View {
        Image(nsImage: NSWorkspace.shared.icon(forFile: app.url.path)).resizable().frame(width: 39, height: 39)
        VStack(alignment: .leading, spacing: 3) {
            HStack {
                Text(app.name).font(.headline)
                if !app.version.isEmpty { Text(app.version).foregroundStyle(.secondary) }
            }.lineLimit(1)
            Text(app.bundleID).font(.callout).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
        }.help(app.url.path)
    }
}

private struct AppReview: View {
    let workspace: Workspace
    let app: InstalledApp
    @State private var extras = Set<URL>()
    @State private var running = true

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 14) {
                AppTitle(app: app)
                Spacer()
                if let size = app.bytes { Text(bytes(size)).font(.title3.bold()) }
                if !workspace.ignored.overlaps(app.url) { IgnoreButton(workspace: workspace, url: app.url) }
                RevealButton(url: app.url)
            }.padding(16).panel()
            Text(shortPath(app.url)).textSelection(.enabled).foregroundStyle(.secondary)
            if let blocked = app.blocked {
                Label(blocked, systemImage: "lock").foregroundStyle(.secondary)
            } else {
                if running {
                    Label("Quit \(app.name) before uninstalling.", systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.orange)
                }
                Text("Related files").font(.title2.bold()).padding(.top, 6)
                Text("Optional items match the bundle ID. Other copies of this app may use them. Application Support, containers and privileged helpers stay in place.")
                    .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                if app.extras.isEmpty {
                    Text("No separate cache, logs or preferences to offer.").foregroundStyle(.secondary)
                } else {
                    ToolList(workspace: workspace, items: app.extras, selection: $extras)
                }
            }
            Spacer(minLength: 0)
            HStack {
                let total = app.extras.reduce(app.bytes ?? 0) { extras.contains($1.url) ? $0 + ($1.bytes ?? 0) : $0 }
                if app.bytes != nil { Text("App + \(extras.count) \(extras.count == 1 ? "item" : "items") · \(bytes(total))").font(.headline) }
                Spacer()
                Button("Review Uninstall…") {
                    workspace.toolRequest = ToolRequest(action: .uninstall(app, extras))
                }.buttonStyle(.borderedProminent).controlSize(.large)
                    .disabled(workspace.locked || running || app.blocked != nil || app.bytes == nil)
            }
        }.task {
            while !Task.isCancelled {
                running = appIsRunning(app.bundleID)
                try? await Task.sleep(for: .seconds(2))
            }
        }
    }
}
