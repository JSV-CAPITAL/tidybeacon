import SwiftUI

@main
struct DiskCoveApp: App {
    @State private var workspace = Workspace()

    var body: some Scene {
        Window("DiskCove", id: "main") {
            ContentView(workspace: workspace)
                .frame(minWidth: 930, minHeight: 650)
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 1060, height: 734)
        .commands {
            CommandMenu("Storage") {
                Button("Scan for Clutter") { workspace.start(.cleanup) }
                    .keyboardShortcut("r").disabled(workspace.locked)
                Button("Analyze Folder…") { workspace.chooseFolder(.space) }
                    .keyboardShortcut("o").disabled(workspace.locked)
                Button("Find Duplicates…") { workspace.chooseFolder(.duplicates) }
                    .keyboardShortcut("d", modifiers: [.command, .shift]).disabled(workspace.locked)
                Divider()
                Button("Open Trash") { workspace.openTrash() }
            }
            CommandGroup(after: .windowArrangement) {
                ForEach(Array(Page.allCases.enumerated()), id: \.element) { index, page in
                    Button(page.rawValue) { workspace.page = page }
                        .keyboardShortcut(KeyEquivalent(Character(String(index + 1))))
                        .disabled(workspace.moving || workspace.plan != nil)
                }
            }
        }
    }
}
