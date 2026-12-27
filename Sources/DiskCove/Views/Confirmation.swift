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
            TrashImpact(amount: plan.bytes)
            Text("Quit affected apps and eject any mounted installers first. Moving synced files can affect other devices.")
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
                            Spacer(minLength: 8)
                            Text(bytes(item.allocated)).monospacedDigit().fixedSize()
                            RevealButton(url: item.url)
                        }
                        Divider()
                    }
                }.padding(14)
            }.frame(height: min(210, CGFloat(plan.files.count) * 70 + 44)).panel(12)
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Move to Trash", role: .destructive, action: confirm)
                    .buttonStyle(.borderedProminent).tint(.red)
            }.controlSize(.large)
        }.frame(width: 525).padding(25)
    }
}

private struct TrashImpact: View {
    let amount: Int64?
    var count: Int?

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "trash").font(.title2).foregroundStyle(Color.ocean).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                let size = amount.map { "\(bytes($0)) on disk" } ?? "Size unavailable"
                Text(count.map { "\($0.formatted()) selected · \(size)" } ?? size)
                    .font(.headline).monospacedDigit()
                Text("Items still use space in Trash. Check Recovery Center or Finder before emptying it.")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
        .padding(12).background(Color.ocean.opacity(0.08), in: RoundedRectangle(cornerRadius: 12))
    }
}

struct ToolConfirmation: View {
    let request: ToolRequest
    @State private var filesReviewed = false
    @State private var appsReviewed = false
    let confirm: () -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            switch request.action {
            case .smart(let plan):
                Text("Review selected tasks").font(.title.bold())
                if let cleanup = plan.cleanup {
                    TrashImpact(amount: cleanup.bytes, count: cleanup.count)
                    if let goal = plan.goal {
                        Text("Goal · \(bytes(goal)) more free space. Moving items to Trash won’t release their storage yet.")
                            .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                }
                Text("Check every task below. Save work and quit affected apps. Stop between items to leave remaining tasks untouched.")
                    .fixedSize(horizontal: false, vertical: true)
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 10) {
                        ForEach(plan.cleanup?.sections ?? []) { section in
                            Text("Move to Trash · \(section.id.rawValue)").font(.headline).foregroundStyle(Color.ocean)
                            Text(section.id.reason).font(.callout).foregroundStyle(.secondary)
                            ForEach(section.items) { item in
                                HStack {
                                    VStack(alignment: .leading, spacing: 5) {
                                        Text(shortPath(item.url))
                                        if let keeper = item.keeper {
                                            Text("Keep · \(shortPath(keeper.url))").foregroundStyle(.secondary)
                                        }
                                    }.textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                                    Spacer()
                                    Text(bytes(item.bytes)).monospacedDigit().fixedSize()
                                    InsightButton(url: item.url) { section.insight(for: item) }
                                    RevealButton(url: item.url)
                                }
                                Divider()
                            }
                        }
                        if !plan.helpers.isEmpty {
                            Text("Disable at login").font(.headline).foregroundStyle(Color.ocean)
                            Text("This can interrupt background features. Re-enable in Startup Items.")
                            ForEach(plan.helpers) { helper in
                                Text(helper.label).fontWeight(.medium)
                                Text(helper.program ?? helper.url.path).foregroundStyle(.secondary)
                                Divider()
                            }
                        }
                        if plan.refresh {
                            Text("Update ClamAV signatures").font(.headline).foregroundStyle(Color.ocean)
                            Text("FreshClam will contact the signature service. Files stay on this Mac.")
                            Divider()
                        }
                        if let queue = plan.updates {
                            Text("App updates").font(.headline).foregroundStyle(Color.ocean)
                            publisherNotice(queue)
                            ForEach(queue.items) { update in
                                Text("\(update.name)  ·  \(update.installed) → \(update.latest)").fontWeight(.medium)
                                Text("\(shortPath(update.appURL))  ·  \(update.source)").foregroundStyle(.secondary)
                                Divider()
                            }
                        }
                    }.textSelection(.enabled).padding(12)
                }.frame(height: 196).panel(12)
                let personal = plan.cleanup?.sections.contains {
                    [.copies, .personalCopies, .largeFiles, .mail, .installers, .advanced].contains($0.id)
                } == true
                if personal {
                    Toggle("I reviewed my files and any copies I’m keeping.", isOn: $filesReviewed)
                }
                if plan.updates != nil {
                    Toggle("Allow the listed sources to replace these apps. TidyBeacon can’t undo an update.", isOn: $appsReviewed)
                        .fixedSize(horizontal: false, vertical: true)
                }
                actions("Run Selected", destructive: plan.cleanup != nil || !plan.helpers.isEmpty,
                        disabled: (personal && !filesReviewed) || (plan.updates != nil && !appsReviewed))
            case .restore(let files):
                let folders = files.filter(\.isFolder).count
                let documents = files.count - folders
                let selection = [documents > 0 ? "\(documents.formatted()) \(documents == 1 ? "file" : "files")" : nil,
                                 folders > 0 ? "\(folders.formatted()) \(folders == 1 ? "folder" : "folders")" : nil]
                    .compactMap { $0 }.joined(separator: " and ")
                Text("Put \(selection) back?").font(.title.bold())
                Text("TidyBeacon rechecks each item and its original location. Existing items won’t be replaced. Restoring synced files can affect other devices.")
                if folders > 0 {
                    Label("Quit the affected apps and stop active builds before restoring folders.",
                          systemImage: "folder.badge.questionmark")
                }
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 10) {
                        ForEach(files, id: \.id) { record in
                            RecoveryPaths(receipt: record)
                            Divider()
                        }
                    }.padding(12)
                }.frame(height: min(240, CGFloat(files.count) * 110 + 30)).panel(12)
                actions("Put Back", destructive: false,
                        disabled: files.isEmpty || Set(files.map(\.destinationKey)).count != files.count)
            case .manageApps(let plan):
                if plan.isLeftovers {
                    Text("Move related files to Trash?").font(.title.bold())
                    Text("TidyBeacon will check that the app is still in Trash. Another copy might still use these files. Removing preferences can reset settings.")
                } else if plan.isReset {
                    Text("Reset selected app data?").font(.title.bold())
                    Text("The app stays installed. Only checked items move to Trash. Settings may be lost and macOS can recreate preferences. Quit the app first.")
                } else {
                    Text("Uninstall \(plan.apps.count.formatted()) apps?").font(.title.bold())
                    Text("Quit the selected apps first. Each app moves to Trash before its checked files. If the app can’t move, its related files stay in place.")
                }
                trash(plan.items)
            case .mail(let items):
                Text("Move downloaded attachments to Trash?").font(.title.bold())
                Text("Quit Mail and close editors. These copies may contain your only edits. Keep a backup and check the original messages first. TidyBeacon leaves mailboxes alone.")
                trash(items)
            case .ai(let items):
                Text("Move selected AI data to Trash?").font(.title.bold())
                Text("Quit assistants and model servers and stop training first. Caches may need rebuilding. Model folders can include imported weights and several revisions. Keep a backup of unique files.")
                trash(items)
            case .privacy(let entry):
                Text("Reset \(entry.category.rawValue) access?").font(.title.bold())
                Text("\(entry.app.name) · \(entry.app.bundleID)").font(.headline).textSelection(.enabled)
                Text("Quit this app first. macOS will forget any previous approval or denial for this permission in your account. The app may ask again. Copies with the same bundle ID can share this decision.")
                paths([entry.app.url])
                actions("Reset Permission")
            case .browser(let items):
                Text("Move browser caches to Trash?").font(.title.bold())
                Text("Quit the affected browsers first. Pages may load more slowly while the caches rebuild. Cookies, history, passwords and open tabs stay in place.")
                trash(items)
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
            case .upgrade(let queue):
                Text(queue.items.count == 1 ? "Update this app?" : "Update \(queue.items.count) apps?").font(.title.bold())
                Text("Save your work and quit these apps first. Each source replaces one app at a time. Running apps are skipped. TidyBeacon can stop between apps and can’t undo an update.")
                publisherNotice(queue)
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 10) {
                        ForEach(queue.items) { update in
                            Text("\(update.name)  ·  \(update.installed) → \(update.latest)").font(.headline)
                            Text("\(shortPath(update.appURL))  ·  \(update.source)")
                                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                            Divider()
                        }
                    }.textSelection(.enabled).padding(12)
                }.frame(height: queue.items.count == 1 ? 95 : 215).panel(12)
                actions("Install Updates", destructive: false)
            case .leftovers(let items):
                Text("Move possible leftovers to Trash?").font(.title.bold())
                Text("An app in another location may still use these files. Removing preferences can reset settings. Check each path before continuing.")
                trash(items)
            case .uninstall(let app, let extras):
                Text("Uninstall \(app.name)?").font(.title.bold())
                Text("The app and checked items will move to Trash. Other copies may share preferences, logs or caches.")
                trash(app.extras.filter { extras.contains($0.url) }, app: app)
            case .advanced(let items):
                Text("Move selected items to Trash?").font(.title.bold())
                Text("Finish builds and downloads first. Package managers may need to download files again. A partial installer you remove may no longer resume. Backups, archives and simulator data stay in place.")
                trash(items)
            case .xcode(let items):
                Text("Move Xcode data to Trash?").font(.title.bold())
                Text("Quit Xcode and finish builds first. Later builds may take longer. Restore any logs you need before emptying Trash.")
                trash(items)
            case .docker(let report):
                Label("Permanently prune build cache?", systemImage: "exclamationmark.triangle.fill")
                    .font(.title2.bold()).foregroundStyle(.orange)
                Text("\(bytes(report.bytes)) estimated inside Docker · \(report.count.formatted()) eligible records")
                    .font(.headline).monospacedDigit()
                Text("This bypasses Trash and cannot be undone.").fontWeight(.semibold)
                Text("Finish builds first. Docker Desktop decides which unused build cache entries older than seven days to remove. Free space on your Mac may change by a different amount.")
                Text("Images, containers and volumes are excluded.").foregroundStyle(.secondary)
                actions("Prune Build Cache")
            }
        }.fixedSize(horizontal: false, vertical: true).frame(width: 500, alignment: .leading).padding(24)
    }

    @ViewBuilder private func publisherNotice(_ queue: UpdateQueue) -> some View {
        ForEach(queue.items) { update in
            if case .publisher(let app) = update {
                Text("Download \(bytes(app.bytes)) from iterm2.com. TidyBeacon verifies the archive and signed app, then moves the old copy to Trash after replacement.")
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    @ViewBuilder private func trash(_ items: [ToolItem], app: InstalledApp? = nil) -> some View {
        let urls = (app.map { [$0.url] } ?? []) + items.map(\.url)
        let sizes = (app.map { [$0.bytes] } ?? []) + items.map(\.bytes)
        TrashImpact(amount: CleanupOutcome.total(sizes), count: urls.count)
        paths(urls)
        actions("Move to Trash")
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
        }.frame(height: min(210, CGFloat(urls.count) * 54 + 30)).panel(12)
    }

    private func actions(_ title: String, destructive: Bool = true, disabled: Bool = false) -> some View {
        HStack {
            Spacer()
            Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
            Button(title, role: destructive ? .destructive : nil, action: confirm)
                .buttonStyle(.borderedProminent).tint(destructive ? .red : .action).disabled(disabled)
        }.controlSize(.large)
    }
}
