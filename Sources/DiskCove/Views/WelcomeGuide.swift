import SwiftUI

struct WelcomeGuide: View {
    let workspace: Workspace
    @State private var step = 0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(spacing: 0) {
            if let image = Bundle.main.image(forResource: "Cove") {
                Image(nsImage: image).resizable().scaledToFit().accessibilityHidden(true)
            }
            VStack(alignment: .leading, spacing: 18) {
                HStack(spacing: 6) {
                    ForEach(0..<3) { index in
                        Capsule().fill(index == step ? Color.ocean : .secondary.opacity(0.25))
                            .frame(width: index == step ? 24 : 8, height: 6)
                    }
                    Text("Step \(step + 1) of 3").font(.callout).foregroundStyle(.secondary)
                }
                VStack(alignment: .leading, spacing: 14) {
                    switch step {
                    case 0:
                        Text("Welcome to DiskCove").font(.largeTitle.bold())
                        tip("sparkles", "Start with Overview", "See free space, live health alerts and what to review next. You decide when to start a scan.")
                        tip("magnifyingglass", "Find a tool", "Press ⌘F to search for a task like “duplicates” or “Xcode”. Press ⌘1 to return to Overview.")
                    case 1:
                        Text("Your first Smart Scan").font(.largeTitle.bold())
                        tip("internaldrive", "Scan on your Mac", "Check older caches and logs, Downloads and Xcode build data. The scan reads files locally and leaves everything unselected.")
                        tip("folder.badge.questionmark", "Choose which folders to allow", "macOS may ask for folder access. You can decline and review any skipped areas when the scan finishes.")
                    default:
                        Text("Review before you clean").font(.largeTitle.bold())
                        tip("trash", "Check your selection", "Review the files before confirming. Moving them to Trash only frees space once you empty it.")
                        tip("clock.arrow.circlepath", "Know what you can undo", "Activity offers Put Back for eligible files still in Trash. Some actions, like pruning Docker’s build cache, are permanent.")
                    }
                }.id(step).transition(.opacity)
                Spacer(minLength: 0)
                HStack {
                    if step < 2 {
                        Button("Skip Guide", action: workspace.closeGuide).buttonStyle(.link)
                            .keyboardShortcut(.cancelAction)
                    }
                    Spacer()
                    if step > 0 { Button("Back") { step -= 1 } }
                    Button(step == 2 ? "Done" : "Next") {
                        if step == 2 { workspace.closeGuide() } else { step += 1 }
                    }.buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
                }.controlSize(.large)
            }
            .animation(reduceMotion ? nil : .easeOut(duration: 0.18), value: step)
            .padding(.horizontal, 30).padding(.vertical, 24)
            .frame(height: 328, alignment: .topLeading)
        }
        .frame(width: 540)
        .interactiveDismissDisabled()
    }

    private func tip(_ icon: String, _ title: String, _ detail: String) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: icon).font(.title2).foregroundStyle(Color.ocean)
                .frame(width: 32, height: 32).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.headline)
                Text(detail).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }.accessibilityElement(children: .combine)
    }
}
