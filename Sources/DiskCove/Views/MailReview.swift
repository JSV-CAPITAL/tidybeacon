import SwiftUI
import CoveCore

struct MailReview: View {
    let workspace: Workspace
    @State private var revision = 0

    var body: some View {
        if revision == 0 && workspace.reviewTool != .mail {
            VStack(spacing: 16) {
                Image(systemName: "envelope.open").font(.system(size: 40, weight: .medium))
                    .foregroundStyle(Color.ocean).frame(width: 88, height: 88)
                    .background(Color.ocean.opacity(0.10), in: RoundedRectangle(cornerRadius: 24))
                Text("Review downloaded attachments").font(.title.bold())
                Text("Find local copies opened from Apple Mail and unchanged for at least 30 days. DiskCove checks the Mail Downloads folder without opening messages or reading attachment contents.")
                    .lineSpacing(3).multilineTextAlignment(.center).frame(maxWidth: 460).foregroundStyle(.secondary)
                Button("Scan Mail Downloads") { revision += 1 }
                    .buttonStyle(.borderedProminent).controlSize(.large).disabled(workspace.locked)
                Text("Quit Mail first. macOS may ask for access.").font(.callout).foregroundStyle(.secondary)
            }.frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            VStack(alignment: .leading, spacing: 14) {
                HStack {
                    Text("Apple Mail attachments").font(.title2.bold())
                    Spacer()
                    Button { revision += 1 } label: { Label("Rescan", systemImage: "arrow.clockwise") }
                        .disabled(workspace.locked)
                }
                Inspection(title: "Checking downloaded copies…", load: { [mail = workspace.mail, ignored = workspace.ignored, snapshot = workspace.care?.mail, revision] in
                    if revision == 0, let snapshot { return snapshot }
                    return try mail.scan(ignoring: ignored, isRunning: appIsRunning)
                }) { report in
                    if report.running {
                        ContentUnavailableView("Mail is running", systemImage: "pause.circle",
                            description: Text("Save your drafts, quit Mail and rescan."))
                    } else if report.unavailable {
                        ContentUnavailableView("Mail Downloads unavailable", systemImage: "lock",
                            description: Text("The folder is protected or unreadable. Check Privacy & Security in System Settings if you want to allow access."))
                    } else if report.items.isEmpty {
                        ContentUnavailableView("No eligible copies", systemImage: "envelope.open",
                            description: Text("Only recognized attachments in individual download folders unchanged for 30 days qualify."))
                    } else {
                        MailSelection(workspace: workspace, items: report.items)
                    }
                    if report.skipped > 0 {
                        Text("\(report.skipped.formatted()) recent, unsupported or inaccessible entries skipped.")
                            .font(.callout).foregroundStyle(.secondary)
                    }
                }.id(revision)
            }
        }
    }
}

private struct MailSelection: View {
    let workspace: Workspace
    let items: [ToolItem]
    @State private var selection = Set<URL>()
    @State private var search = ""

    var body: some View {
        let selected = items.filter { selection.contains($0.url) }
        let matches = items.filter { search.isEmpty || $0.label.localizedCaseInsensitiveContains(search) }
        Text("Check for unique edits in Finder and keep a backup. Only the local copies you select will move to Trash. Your messages stay in Mail.")
            .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        HStack {
            Text("\(matches.count.formatted()) shown · \(bytes(matches.reduce(0) { $0 + ($1.bytes ?? 0) }))").font(.headline)
            Spacer()
            TextField("Search attachments", text: $search).textFieldStyle(.roundedBorder).frame(width: 210)
        }
        if matches.isEmpty {
            ContentUnavailableView.search(text: search)
        } else {
            ToolList(workspace: workspace, items: matches, selection: $selection)
        }
        HStack {
            VStack(alignment: .leading, spacing: 4) {
                Text("\(selected.count) selected · \(bytes(selected.reduce(0) { $0 + ($1.bytes ?? 0) }))").font(.headline)
                Text("Includes selections hidden by search.").font(.callout).foregroundStyle(.secondary)
            }
            Spacer()
            Button("Clear") { selection.removeAll() }.disabled(selection.isEmpty)
            Button("Review Selection…") {
                workspace.toolRequest = ToolRequest(action: .mail(selected))
            }.buttonStyle(.borderedProminent).controlSize(.large).disabled(selected.isEmpty || workspace.locked)
        }
    }
}
