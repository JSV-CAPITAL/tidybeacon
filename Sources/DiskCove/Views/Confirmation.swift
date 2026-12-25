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
            if plan.comparesImages {
                Label("Similar images may have different details or edits. Check the image you’re keeping.", systemImage: "photo.stack")
                    .fixedSize(horizontal: false, vertical: true)
            } else if !plan.keepers.isEmpty {
                Label("Check the copies you’re keeping. Tags, resource forks and other metadata can differ.", systemImage: "doc.on.doc")
                    .fixedSize(horizontal: false, vertical: true)
            }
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
                description: Text("Cleanups, settings changes, updates and any errors appear here until you quit DiskCove."))
        } else {
            let successes = workspace.receipts.filter { $0.failure == nil }
            let restored = Set(successes.compactMap { entry -> UUID? in
                if case .restore(let record, _) = entry { return record.id }
                return nil
            })
            VStack(alignment: .leading, spacing: 14) {
                Text("\(successes.count.formatted()) of \(workspace.receipts.count.formatted()) completed this session").font(.title2.bold())
                Text("Put Back restores eligible files from this session. For other items, check Trash in Finder. Activity clears on quit.")
                    .foregroundStyle(.secondary)
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 12) {
                        ForEach(workspace.receipts.indices, id: \.self) { index in
                            let receipt = workspace.receipts[index]
                            VStack(alignment: .leading, spacing: 6) {
                                switch receipt {
                                case .file(let result): HStack { FileLine(file: result.file) }
                                case .restore(let record, _):
                                    Text(shortPath(record.original)).textSelection(.enabled)
                                case .tool(let result):
                                    HStack {
                                        Text(result.item.label).fontWeight(.medium)
                                        Spacer()
                                        if let size = result.item.bytes { Text(bytes(size)) }
                                    }
                                    Text(shortPath(result.item.url)).foregroundStyle(.secondary).textSelection(.enabled)
                                case .docker:
                                    Text("Docker build cache").fontWeight(.medium)
                                case .privacy(let entry, _):
                                    Text("\(entry.app.name) · \(entry.category.rawValue) privacy reset").fontWeight(.medium)
                                    Text(entry.app.bundleID).foregroundStyle(.secondary).textSelection(.enabled)
                                case .cloud(let result):
                                    Text(result.file.url.lastPathComponent).fontWeight(.medium)
                                    Text(shortPath(result.file.url)).foregroundStyle(.secondary).textSelection(.enabled)
                                case .startup(let item, _, _):
                                    Text(item.label).fontWeight(.medium)
                                    Text(shortPath(item.url)).foregroundStyle(.secondary).textSelection(.enabled)
                                case .upgrade(let update, _):
                                    Text("\(update.appURL.lastPathComponent)  ·  \(update.installed) → \(update.latest)").fontWeight(.medium)
                                    Text(shortPath(update.appURL)).foregroundStyle(.secondary).textSelection(.enabled)
                                }
                                if let failure = receipt.failure {
                                    Label(failure, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                                } else if case .restore = receipt {
                                    Label("Restored to the original folder", systemImage: "arrow.uturn.backward.circle")
                                        .foregroundStyle(.secondary)
                                } else if case .privacy = receipt {
                                    Label("macOS accepted the reset request. The app may ask again.", systemImage: "hand.raised")
                                        .foregroundStyle(.secondary)
                                } else if case .cloud = receipt {
                                    Label("Local download removed. Open in Finder to download again.", systemImage: "icloud")
                                        .foregroundStyle(.secondary)
                                } else if case .startup(_, let enabled, _) = receipt {
                                    Label(enabled ? "Startup enabled" : "Startup disabled", systemImage: "checkmark.circle")
                                        .foregroundStyle(.secondary)
                                } else if case .upgrade = receipt {
                                    Label("Updated with Homebrew", systemImage: "checkmark.circle").foregroundStyle(.secondary)
                                } else if case .docker(let reclaimed?, _) = receipt {
                                    Label("Docker reported \(bytes(reclaimed)) reclaimed", systemImage: "checkmark.circle")
                                        .foregroundStyle(.secondary)
                                } else {
                                    HStack {
                                        Label("Moved to Trash", systemImage: "checkmark.circle").foregroundStyle(.secondary)
                                        if let record = receipt.recovery {
                                            Spacer()
                                            if restored.contains(record.id) {
                                                Text("Restored").foregroundStyle(.secondary)
                                            } else {
                                                Button("Put Back…") { workspace.toolRequest = ToolRequest(action: .restore(record)) }
                                                    .disabled(workspace.locked).accessibilityHint(record.original.lastPathComponent)
                                            }
                                        }
                                    }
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

struct ToolConfirmation: View {
    let request: ToolRequest
    let confirm: () -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            switch request.action {
            case .restore(let record):
                Text("Put this file back?").font(.title.bold())
                Text("DiskCove will restore the file from Trash to its original location. It won’t replace an existing item. Restoring a synced file can affect other devices.")
                Text("From Trash").font(.headline)
                paths([record.trashed])
                Text("Original location").font(.headline)
                Text(shortPath(record.original)).textSelection(.enabled)
                actions("Put Back", destructive: false)
            case .mail(let items):
                Text("Move downloaded attachments to Trash?").font(.title.bold())
                Text("Quit Mail and close editors. These copies may contain your only edits. Keep a backup and check the original messages first. DiskCove leaves mailboxes alone.")
                Text("\(items.count) selected · \(bytes(items.reduce(0) { $0 + ($1.bytes ?? 0) })) on disk").font(.headline)
                paths(items.map(\.url))
                actions("Move to Trash")
            case .ai(let items):
                Text("Move selected models to Trash?").font(.title.bold())
                Text("Quit model servers and stop training first. These folders can include imported weights and multiple revisions. Keep backups of anything you can’t download again.")
                Text("\(items.count) selected · \(bytes(items.reduce(0) { $0 + ($1.bytes ?? 0) })) on disk").font(.headline)
                paths(items.map(\.url))
                actions("Move to Trash")
            case .privacy(let entry):
                Text("Reset \(entry.category.rawValue) access?").font(.title.bold())
                Text("\(entry.app.name) · \(entry.app.bundleID)").font(.headline).textSelection(.enabled)
                Text("Quit this app first. macOS will forget any previous approval or denial for this permission in your account. The app may ask again. Copies with the same bundle ID can share this decision.")
                paths([entry.app.url])
                actions("Reset Permission")
            case .browser(let items):
                Text("Move browser caches to Trash?").font(.title.bold())
                Text("Quit the affected browsers first. Pages may load more slowly while the caches rebuild. Cookies, history, passwords and open tabs stay in place.")
                paths(items.map(\.url))
                actions("Move to Trash")
            case .startup(let item, let enabled):
                Text(enabled ? "Enable this startup item?" : "Disable this startup item?").font(.title.bold())
                Text(item.label).font(.headline).textSelection(.enabled)
                if let program = item.program {
                    Text(program).foregroundStyle(.secondary).textSelection(.enabled)
                }
                Text(enabled
                    ? "Allow this helper to start for your account. Only enable software you recognize and trust."
                    : "This can interrupt backups, syncing or updates. A running helper stays open. You can enable it again in Startup Items.")
                paths([item.url])
                actions(enabled ? "Enable Startup" : "Disable Startup", destructive: false)
            case .cloud(let files):
                Text("Remove local downloads?").font(.title.bold())
                Text("The originals stay in iCloud Drive. You’ll need an internet connection to download them again. Close open files and leave anything you need offline unchecked.")
                Text("\(files.count) selected · \(bytes(files.reduce(0) { $0 + $1.allocated })) on disk").font(.headline)
                paths(files.map(\.url))
                actions("Remove Downloads", destructive: false)
            case .upgrade(let update):
                Text("Update \(update.appURL.deletingPathExtension().lastPathComponent)?").font(.title.bold())
                Text("\(update.installed) → \(update.latest)  ·  homebrew/cask/\(update.token)").textSelection(.enabled)
                Text("Save your work and quit the app first. Homebrew will download and replace this copy. DiskCove can’t undo an update.")
                paths([update.appURL])
                actions("Update with Homebrew", destructive: false)
            case .leftovers(let items):
                Text("Move possible leftovers to Trash?").font(.title.bold())
                Text("An app in another location may still use these files. Removing preferences can reset settings. Check each path before continuing.")
                paths(items.map(\.url))
                actions("Move to Trash")
            case .uninstall(let app, let extras):
                Text("Uninstall \(app.name)?").font(.title.bold())
                Text("The app and checked items will move to Trash. Other copies may share preferences, logs or caches.")
                paths([app.url] + app.extras.filter { extras.contains($0.url) }.map(\.url))
                actions("Move to Trash")
            case .xcode(let items):
                Text("Move Xcode data to Trash?").font(.title.bold())
                Text("Quit Xcode and finish builds first. Later builds may take longer. Restore any logs you need before emptying Trash.")
                paths(items.map(\.url))
                actions("Move to Trash")
            case .docker(let report):
                Label("Permanently prune build cache?", systemImage: "exclamationmark.triangle.fill")
                    .font(.title2.bold()).foregroundStyle(.orange)
                Text("Docker Desktop will remove unused build cache older than seven days on this Mac. This bypasses Trash and cannot be undone.")
                Text("The scan found \(report.count.formatted()) eligible records (\(bytes(report.bytes)) estimated). Docker decides what is unused at execution. Finish builds before continuing.")
                Text("Images, containers and volumes are excluded.").foregroundStyle(.secondary)
                actions("Prune Build Cache")
            }
        }.fixedSize(horizontal: false, vertical: true).frame(width: 500, alignment: .leading).padding(24)
    }

    private func paths(_ urls: [URL]) -> some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 12) {
                ForEach(urls, id: \.self) { url in
                    HStack {
                        Text(shortPath(url)).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                        Spacer()
                        RevealButton(url: url)
                    }
                }
            }.padding(12)
        }.frame(height: min(240, CGFloat(urls.count) * 54 + 30)).panel(12)
    }

    private func actions(_ title: String, destructive: Bool = true) -> some View {
        HStack {
            Spacer()
            Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
            Button(title, role: destructive ? .destructive : nil, action: confirm)
                .buttonStyle(.borderedProminent).tint(destructive ? .red : .ocean)
        }.controlSize(.large)
    }
}
