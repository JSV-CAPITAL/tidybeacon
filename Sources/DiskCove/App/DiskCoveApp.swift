import SwiftUI

@main
struct DiskCoveApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @State private var workspace = Workspace()
    @State private var metrics = Metrics()
    @AppStorage("showMenuMonitor") private var showMenuMonitor = true

    var body: some Scene {
        WindowGroup("DiskCove", id: "main", for: String.self) { _ in
            ContentView(workspace: workspace, metrics: metrics)
                .frame(minWidth: 930, minHeight: 650)
                .onAppear { delegate.workspace = workspace }
        } defaultValue: { "dashboard" }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 1060, height: 734)
        .commands {
            CommandGroup(replacing: .newItem) {}
            CommandMenu("Storage") {
                Button("Smart Scan") { workspace.startSmartScan() }
                    .keyboardShortcut("r", modifiers: [.command, .shift]).disabled(workspace.locked)
                Button("Scan for Clutter") { workspace.start(.cleanup) }
                    .keyboardShortcut("r").disabled(workspace.locked)
                Button("Scan Downloads") { workspace.start(.downloads) }
                    .keyboardShortcut("j").disabled(workspace.locked)
                Button("Mail Downloads") { workspace.page = .mail }.disabled(workspace.moving || workspace.reviewing)
                Button("Trash Review") { workspace.page = .trash }.disabled(workspace.moving || workspace.reviewing)
                Button("Analyze Folder…") { workspace.chooseFolder(.space) }
                    .keyboardShortcut("o").disabled(workspace.locked)
                Button("Find Duplicates…") { workspace.chooseFolder(.duplicates) }
                    .keyboardShortcut("d", modifiers: [.command, .shift]).disabled(workspace.locked)
                Button("Review Large & Old Files…") { workspace.chooseFolder(.files) }.disabled(workspace.locked)
                Button("Find Similar Images…") { workspace.chooseFolder(.similar) }.disabled(workspace.locked)
                Divider()
                Button("Ignore List") { workspace.page = .ignored }.disabled(workspace.moving || workspace.reviewing)
                Button("Open Trash") { workspace.openTrash() }
            }
            CommandGroup(after: .windowArrangement) {
                ForEach(Array(Page.allCases.prefix(10).enumerated()), id: \.element) { index, page in
                    Button(page.rawValue) { workspace.page = page }
                        .keyboardShortcut(KeyEquivalent(Character(String((index + 1) % 10))))
                        .disabled(workspace.moving || workspace.reviewing)
                }
            }
        }

        MenuBarExtra(isInserted: $showMenuMonitor) {
            MenuMonitor(workspace: workspace, metrics: metrics)
        } label: {
            MenuReading(metrics: metrics)
        }
        .menuBarExtraStyle(.window)
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    weak var workspace: Workspace?

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let workspace, workspace.moving else { return .terminateNow }
        workspace.error = "An operation is still running. Quit again once Activity shows the result."
        return .terminateCancel
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate()
    }
}
