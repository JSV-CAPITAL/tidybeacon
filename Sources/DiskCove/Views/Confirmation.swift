import SwiftUI
import CoveCore

struct Confirmation: View {
    let plan: TrashPlan
    let confirm: () -> Void
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        VStack(alignment: .leading, spacing: 15) {
            Text("Move \(plan.files.count.formatted()) \(plan.files.count == 1 ? "file" : "files") to Trash?")
                .font(.title.bold())
            Text("\(bytes(plan.bytes)) on disk. Space stays occupied until you empty Trash. Quit affected apps and eject any mounted installers first.")
                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 12) {
                    ForEach(plan.files) { item in
                        HStack {
                            VStack(alignment: .leading, spacing: 6) {
                                Text(shortPath(item.url)).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                                if let keeper = plan.keepers[item.url] {
                                    Text("Keep  ·  \(shortPath(keeper.url))").font(.callout).foregroundStyle(.secondary)
                                        .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                                }
                            }
                            Spacer()
                            RevealButton(url: item.url)
                        }
                        Divider()
                    }
                }.padding(14)
            }.frame(height: 245).panel(12)
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Move to Trash", role: .destructive, action: confirm)
                    .buttonStyle(.borderedProminent).tint(.red)
            }.controlSize(.large)
        }.frame(width: 525).padding(25)
    }
}

struct Activity: View {
    let workspace: Workspace
    var body: some View {
        if workspace.receipts.isEmpty {
            ContentUnavailableView("No activity this session", systemImage: "clock.arrow.circlepath",
                description: Text("Files you move to Trash and any errors will appear here until you quit DiskCove."))
        } else {
            let successes = workspace.receipts.filter { $0.failure == nil }
            VStack(alignment: .leading, spacing: 14) {
                Text("\(successes.count.formatted()) moved to Trash this session").font(.title2.bold())
                Text("To restore a file, open Trash and choose Put Back. This list clears when you quit.")
                    .foregroundStyle(.secondary)
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 12) {
                        ForEach(workspace.receipts.indices, id: \.self) { index in
                            let receipt = workspace.receipts[index]
                            VStack(alignment: .leading, spacing: 6) {
                                HStack { FileLine(file: receipt.file) }
                                if let failure = receipt.failure {
                                    Label(failure, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                                } else {
                                    Label("Moved to Trash", systemImage: "checkmark.circle").foregroundStyle(.secondary)
                                }
                            }
                            Divider()
                        }
                    }.padding(16)
                }.panel()
            }
        }
    }
}
