import SwiftUI
import CoveCore

struct BrowserReview: View {
    let workspace: Workspace
    @State private var revision = 0
    @State private var selected = Set<URL>()
    @State private var showPrivacy = false

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text("Profile caches").font(.title2.bold())
                Spacer()
                Button("History & Cookies…") { showPrivacy = true }
                    .popover(isPresented: $showPrivacy) { privacyHelp }
                Button {
                    selected.removeAll()
                    revision += 1
                } label: { Label("Rescan", systemImage: "arrow.clockwise") }
            }
            Text("Review web and code caches for Chrome, Chromium, Brave, Edge, Vivaldi and Firefox. Sign-ins, history and saved passwords stay in place.")
                .foregroundStyle(.secondary).lineSpacing(2).fixedSize(horizontal: false, vertical: true)
            Inspection(title: "Checking browser cache folders…", load: { [storage = workspace.browsers, ignored = workspace.ignored, snapshot = workspace.reviewTool == .browser ? workspace.care?.browsers : nil, revision] in
                if revision == 0, let snapshot { return snapshot }
                return try storage.scan(ignoring: ignored, isRunning: appIsRunning)
            }) { report in
                if !report.running.isEmpty {
                    Label("Quit \(report.running.formatted(.list(type: .and))) and rescan to include open browsers.",
                          systemImage: "pause.circle")
                        .fixedSize(horizontal: false, vertical: true)
                }
                if report.skipped > 0 {
                    Label("Skipped \(report.skipped) protected or unreadable locations.", systemImage: "info.circle")
                        .foregroundStyle(.secondary)
                }
                if report.items.isEmpty {
                    ContentUnavailableView("No caches ready for review", systemImage: "globe",
                        description: Text("DiskCove checks standard browser profiles in your Library. Use Safari’s own privacy settings for Safari data."))
                } else {
                    ToolList(workspace: workspace, items: report.items, selection: $selected)
                    let picked = report.items.filter { selected.contains($0.url) }
                    HStack {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("\(picked.count) selected · \(bytes(picked.reduce(0) { $0 + ($1.bytes ?? 0) }))").font(.headline)
                            Text("\(bytes(report.items.reduce(0) { $0 + ($1.bytes ?? 0) })) available for review")
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("Clear") { selected.removeAll() }.disabled(selected.isEmpty)
                        Button("Review Selection…") {
                            workspace.toolRequest = ToolRequest(action: .browser(picked))
                        }.buttonStyle(.borderedProminent).controlSize(.large).disabled(picked.isEmpty || workspace.locked)
                    }
                }
            }.id(revision)
        }
    }

    private var privacyHelp: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Manage browsing data").font(.title3.bold())
            Text("Use the browser to choose sites, data types and time ranges. Removing cookies can sign you out. Synced changes can affect other devices.")
                .foregroundStyle(.secondary)
            Divider()
            Link("Safari ↗", destination: URL(string: "https://support.apple.com/guide/safari/manage-cookies-sfri11471/mac")!)
            Text("Settings → Privacy → Manage Website Data")
            Link("Chrome ↗", destination: URL(string: "https://support.google.com/chrome/answer/2392709?co=GENIE.Platform%3DDesktop")!)
            Text("More → Delete browsing data")
            Link("Firefox ↗", destination: URL(string: "https://support.mozilla.org/en-US/kb/delete-browsing-search-download-history-firefox")!)
            Text("History → Clear Recent History")
        }.fixedSize(horizontal: false, vertical: true).padding(20).frame(width: 345)
    }
}
