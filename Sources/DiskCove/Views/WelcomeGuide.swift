import SwiftUI

struct WelcomeGuide: View {
    let workspace: Workspace
    @State private var step = 0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                Text("TidyBeacon").font(.system(size: 26, weight: .semibold))
                    .foregroundStyle(Color.lantern).padding(.leading, 30)
                BeaconScene()
            }.frame(height: 155).background(Color.ink)
            VStack(alignment: .leading, spacing: 18) {
                HStack(spacing: 6) {
                    ForEach(0..<4) { index in
                        Capsule().fill(index == step ? Color.ocean : .secondary.opacity(0.25))
                            .frame(width: index == step ? 24 : 8, height: 6)
                    }
                    Text("Step \(step + 1) of 4").font(.callout).foregroundStyle(.secondary)
                }
                VStack(alignment: .leading, spacing: 14) {
                    switch step {
                    case 0:
                        Text("A checkup for your Mac").font(.largeTitle.bold())
                        tip("sparkles", "Start with Smart Care", "See free space and health alerts. Open Assistant to review findings, schedule scans or set reminders.")
                        tip("magnifyingglass", "Find a tool", "Press ⌘F to search for a task like “duplicates” or “Xcode”. Press ⌘1 to return to Smart Care.")
                    case 1:
                        Text("Your first Smart Scan").font(.largeTitle.bold())
                        tip("internaldrive", "Scan on your Mac", "Review cleanup, protection, performance, apps and storage together. Online updates and Mail are off by default.")
                        tip("folder.badge.questionmark", "Choose which folders to allow", "macOS may ask for folder access. You can decline and review any skipped areas when the scan finishes.")
                    case 2:
                        Text("Choose what to share").font(.largeTitle.bold())
                        tip("folder", "Start with only the folders you need", "Choose locations in Scan Options. If macOS denies access, review Files and Folders and retry the check in Scan Coverage.")
                        tip("lock.shield", "Full Disk Access is optional", "Some protected locations may stay unreadable. Grant broader access only if you need those checks.")
                        HStack {
                            FolderPrivacyButton(workspace: workspace)
                            FolderPrivacyButton(workspace: workspace, full: true)
                        }.tint(.ocean)
                    default:
                        Text("Review before you clean").font(.largeTitle.bold())
                        tip("trash", "Check your selection", "Use Explain This Item for cleanup advice. Files in Trash still occupy space until you empty it.")
                        tip("clock.arrow.circlepath", "Know what you can undo", "Open Recovery Center in Activity to put back eligible files and folders. Some actions, like pruning Docker’s build cache, are permanent.")
                    }
                }.id(step).transition(.opacity)
                Spacer(minLength: 0)
                HStack {
                    if step < 3 {
                        Button("Skip Guide", action: workspace.closeGuide).buttonStyle(.link)
                            .keyboardShortcut(.cancelAction)
                    }
                    Spacer()
                    if step > 0 { Button("Back") { step -= 1 } }
                    Button(step == 3 ? "Done" : "Next") {
                        if step == 3 { workspace.closeGuide() } else { step += 1 }
                    }.buttonStyle(BeaconButton()).keyboardShortcut(.defaultAction)
                }.controlSize(.large)
            }
            .animation(reduceMotion ? nil : .easeOut(duration: 0.18), value: step)
            .padding(.horizontal, 30).padding(.vertical, 24)
            .frame(height: 362, alignment: .topLeading)
        }
        .frame(width: 560).background(Color.canvas)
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
