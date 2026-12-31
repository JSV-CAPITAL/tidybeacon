import SwiftUI
import CoveCore

struct FileUseAdvisory: View {
    var body: some View {
        if let warning = FileUseChecks.pressure.warning {
            Label(warning, systemImage: "exclamationmark.triangle")
                .font(.callout).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
        }
    }
}

struct Confirmation: View {
    @Environment(Workspace.self) private var workspace
    let plan: TrashPlan
    let confirm: () -> Void
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        VStack(alignment: .leading, spacing: 15) {
            TrashSelectionReview(plan: plan)
            if plan.supportsResume { BulkNotice(count: plan.files.count) }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Move to Trash", role: .destructive, action: confirm)
                    .disabled(plan.supportsResume && plan.files.count > workspace.remainingCapacity)
                    .buttonStyle(.borderedProminent).tint(.red)
            }.controlSize(.large)
        }.frame(width: 525).padding(25)
    }
}

private struct BulkNotice: View {
    @Environment(Workspace.self) private var workspace
    let count: Int

    var body: some View {
        if count > 1 && count > workspace.remainingCapacity {
            Text("Space for \(workspace.remainingCapacity) more saved items. Choose fewer, or finish or forget a remaining selection in Activity.").foregroundStyle(.orange)
        } else if count > 1 {
            Text(count > BulkCleanup.batchLimit
                ? "Up to 100 items will be attempted now. Review the rest in Activity. Untouched selections stay on this Mac for up to seven days."
                : "You can pause and review untouched items in Activity for up to seven days.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }
}

private struct TrashSelectionReview: View {
    let plan: TrashPlan
    var requestingQuit = false

    var body: some View {
        VStack(alignment: .leading, spacing: 15) {
            Text("Move \(plan.files.count.formatted()) \(plan.files.count == 1 ? "file" : "files") to Trash?")
                .font(.title.bold())
            TrashImpact(amount: plan.bytes)
            Text(requestingQuit ? "Save your work and eject any mounted installers. Moving synced files can affect other devices." :
                 "Quit affected apps and eject any mounted installers first. Moving synced files can affect other devices.")
                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if plan.comparesImages {
                Label("Similar images may have different details or edits. Check the image you’re keeping.", systemImage: "photo.stack")
                    .fixedSize(horizontal: false, vertical: true)
            } else if !plan.keepers.isEmpty {
                Label("Review each retained copy. File contents and extended attributes must match again before a move.", systemImage: "doc.on.doc")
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
        }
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
                FileUseAdvisory()
            }
            Spacer(minLength: 0)
        }
        .padding(12).background(Color.ocean.opacity(0.08), in: RoundedRectangle(cornerRadius: 12))
    }
}

struct ToolConfirmation: View {
    @Environment(Workspace.self) private var workspace
    let request: ToolRequest
    @State private var filesReviewed = false
    @State private var appsReviewed = false
    @State private var quitApps = false
    @State private var running = Set<String>()
    @State private var targets: [String: UpdateQuitTarget] = [:]
    let updates: UpdateCheck?
    @State private var approveBlocker = false
    let confirm: ([String: UpdateQuitTarget], Bool) -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            if let retry = request.retry {
                Label(retry.remaining ? "Reviewing \(retry.reviewed) of \(retry.total) remaining items in this group. Changed or unavailable items stay untouched." :
                      "Reviewing \(retry.reviewed) of \(retry.total) skipped items. TidyBeacon rechecks eligibility when you confirm.",
                      systemImage: "arrow.clockwise")
                    .font(.callout).fixedSize(horizontal: false, vertical: true)
            }
            if request.splitRequired {
                Text("Save a seven-day plan in Activity. Review and confirm each step separately. No actions run now.").foregroundStyle(.orange)
            } else { BulkNotice(count: request.bulkCount) }
            switch request.action {
            case .retryFiles(let plan, _):
                TrashSelectionReview(plan: plan, requestingQuit: request.retry?.blocker != nil)
                actions("Move to Trash")
            case .smart(let plan):
                Text("Review selected tasks").font(.title.bold())
                if let cleanup = plan.cleanup {
                    TrashImpact(amount: cleanup.bytes, count: cleanup.count)
                    if let goal = plan.goal {
                        Text("Goal · \(bytes(goal)) more free space. Moving items to Trash won’t release their storage yet.")
                            .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                }
                Text(plan.mixed ? "Only review reminders will be saved. No approvals are stored." : "Check every task below. Save work and quit affected apps. Stop between items to leave remaining tasks untouched.")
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
                            Text("This can interrupt background features. Re-enable in Background Items.")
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
                            updateRows(queue)
                        }
                    }.textSelection(.enabled).padding(12)
                }.frame(height: 196).panel(12)
                let personal = plan.cleanup?.sections.contains {
                    [.copies, .personalCopies, .largeFiles, .mail, .installers, .advanced].contains($0.id)
                } == true
                if plan.mixed {
                    HStack {
                        Button("Cancel") { dismiss() }
                        Spacer()
                        Button("Save Plan in Activity") { workspace.saveTasks(request) }
                            .buttonStyle(.borderedProminent)
                    }
                } else {
                    if personal {
                        Toggle("I reviewed my files and any copies I’m keeping.", isOn: $filesReviewed)
                    }
                    if plan.updates != nil {
                        quitOption
                        Toggle("Allow the listed sources to replace these apps. TidyBeacon can’t undo an update.", isOn: $appsReviewed)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    actions("Run Selected", destructive: plan.cleanup != nil || !plan.helpers.isEmpty,
                            disabled: (personal && !filesReviewed) || (plan.updates != nil && !appsReviewed))
                }
            case .restore(let files):
                let folders = files.filter(\.isFolder).count
                let documents = files.count - folders
                let selection = [documents > 0 ? "\(documents.formatted()) \(documents == 1 ? "file" : "files")" : nil,
                                 folders > 0 ? "\(folders.formatted()) \(folders == 1 ? "folder" : "folders")" : nil]
                    .compactMap { $0 }.joined(separator: " and ")
                Text("Put \(selection) back?").font(.title.bold())
                FileUseAdvisory()
                Text("TidyBeacon rechecks each item and its original location. Existing items won’t be replaced. Restoring synced files can affect other devices.")
                if files.contains(where: { $0.application != nil }) {
                    Text("Quit the affected apps. TidyBeacon verifies the original signed app before restoring its data. Apps stay closed. If a check fails, remaining items can stay in Trash.")
                        .font(.callout)
                } else if folders > 0 {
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
                    Text("TidyBeacon checks the original app in Trash. Removing preferences can reset settings. Restore that app first to put back eligible files.")
                } else if plan.isReset {
                    Text("Reset selected app data?").font(.title.bold())
                    Text("The app stays installed. Only checked items move to Trash. Settings may be lost and macOS can recreate preferences. Quit the app first.")
                } else {
                    Text(plan.apps.count == 1 ? "Uninstall \(plan.apps[0].name)?" :
                         "Uninstall \(plan.apps.count.formatted()) apps?").font(.title.bold())
                    Text("Quit the selected apps first. Each app moves to Trash before its checked files. If the app can’t move, its related files stay in place.")
                }
                trash(plan.items, recovery: plan.apps)
            case .mail(let items):
                Text("Move downloaded attachments to Trash?").font(.title.bold())
                if request.retry?.blocker == nil { Text("Quit Mail and close editors.") }
                Text("These copies may contain your only edits. Keep a backup and check the original messages first. TidyBeacon leaves mailboxes alone.")
                trash(items)
            case .ai(let items):
                Text("Move selected AI data to Trash?").font(.title.bold())
                if request.retry?.blocker == nil { Text("Quit assistants and model servers.") }
                Text("Stop training first. Caches may need rebuilding. Model folders can include imported weights and several revisions. Keep a backup of unique files.")
                trash(items)
            case .privacy(let entry):
                Text("Reset \(entry.category.rawValue) access?").font(.title.bold())
                Text("\(entry.app.name) · \(entry.app.bundleID)").font(.headline).textSelection(.enabled)
                Text("Quit this app first. macOS will forget any previous approval or denial for this permission in your account. The app may ask again. Copies with the same bundle ID can share this decision.")
                paths([entry.app.url])
                actions("Reset Permission")
            case .browser(let items):
                Text("Move browser caches to Trash?").font(.title.bold())
                if request.retry?.blocker == nil { Text("Quit the affected browsers first.") }
                Text("Pages may load more slowly while the caches rebuild. Cookies, history, passwords and open tabs stay in place.")
                trash(items)
            case .startup(let item, let enabled):
                Text(enabled ? "Enable this startup item?" : "Disable this startup item?").font(.title.bold())
                Text(item.label).font(.headline).textSelection(.enabled)
                if let program = item.program {
                    Text(program).foregroundStyle(.secondary).textSelection(.enabled)
                }
                Text(enabled
                    ? "Allow this helper to start for your account. Only enable software you recognize and trust."
                    : "This can interrupt backups, syncing or updates. A running helper stays open. You can enable it again in Background Items.")
                paths([item.url])
                actions(enabled ? "Enable Startup" : "Disable Startup", destructive: false)
            case .cloud(let files):
                Text("Remove local downloads?").font(.title.bold())
                Text("The originals stay in iCloud Drive. You’ll need an internet connection to download them again. Close open files and leave anything you need offline unchecked.")
                Text("Other cleanup selections will clear without running. Check measured free space in Activity.")
                    .font(.callout).foregroundStyle(.secondary)
                Text("\(files.count) selected · \(bytes(files.reduce(0) { $0 + $1.allocated })) on disk").font(.headline)
                paths(files.map(\.url))
                actions("Remove Downloads", destructive: false)
            case .upgrade(let queue):
                Text(queue.items.count == 1 ? "Update this app?" : "Update \(queue.items.count) apps?").font(.title.bold())
                Text("Save your work first. Each update is checked and installed separately. Apps still running are skipped. Completed updates can’t be undone.")
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 8) {
                        updateRows(queue)
                    }.textSelection(.enabled).padding(12)
                }.frame(height: queue.items.count == 1 ? 155 : 215).panel(12)
                quitOption
                actions(quitApps ? "Quit and Update" : "Install Updates", destructive: false)
            case .leftovers(let items):
                Text("Move possible leftovers to Trash?").font(.title.bold())
                Text("An app in another location may still use these files. Removing preferences can reset settings. Check each path before continuing.")
                trash(items)
            case .uninstall(let app, let extras):
                Text("Uninstall \(app.name)?").font(.title.bold())
                Text("The app and checked items will move to Trash. Other copies may share preferences, logs or caches.")
                trash(app.extras.filter { extras.contains($0.url) }, app: app, recovery: [app])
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
        .onAppear {
            guard let queue = request.updateQueue else { return }
            for item in queue.items where appIsRunning(item.bundleID) {
                running.insert(item.id)
                if let row = updates?.rows.first(where: { $0.installable == item }) {
                    targets[item.id] = UpdateQuitTarget(row)
                }
            }
        }
    }

    @ViewBuilder private var quitOption: some View {
        if !targets.isEmpty {
            Toggle("Ask \(targets.count) running \(targets.count == 1 ? "app" : "apps") to quit before updating", isOn: $quitApps)
            Text("Only the marked apps will receive a normal quit request. A refusal, relaunch or timeout leaves that app for later.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }

    private func updateRows(_ queue: UpdateQueue) -> some View {
        ForEach(queue.items) { update in
            Text("\(update.name)  ·  \(update.installed) → \(update.latest)").font(.headline)
            Text("\(shortPath(update.appURL))  ·  \(update.source)")
                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if running.contains(update.id) {
                Label(targets[update.id] == nil ? "Running · quit manually to include" :
                      (quitApps ? "Running · will ask to quit" : "Running · will skip if still open"),
                      systemImage: "exclamationmark.circle").foregroundStyle(.orange)
            }
            switch update {
            case .brew(let app):
                Text(app.requirements).font(.callout).foregroundStyle(.secondary)
            case .publisher(let app):
                let minimum = updates?.rows.first { $0.id == update.appURL }?.release?.minimumSystem
                if app.isDiskImage {
                    Text("Signed disk image · mounted read-only and ejected before replacement. No installer scripts will run.")
                        .font(.callout).fixedSize(horizontal: false, vertical: true)
                }
                Text("Download \(bytes(app.bytes)) from \(app.downloadHost)\(minimum.map { " · macOS \($0) or later" } ?? ""). TidyBeacon checks the signature and compatibility before replacement, then moves the previous copy to Trash.")
                    .font(.callout).fixedSize(horizontal: false, vertical: true)
            }
            Divider()
        }
    }

    @ViewBuilder private func trash(_ items: [ToolItem], app: InstalledApp? = nil, recovery: [InstalledApp]? = nil) -> some View {
        let urls = (app.map { [$0.url] } ?? []) + items.map(\.url)
        let sizes = (app.map { [$0.bytes] } ?? []) + items.map(\.bytes)
        TrashImpact(amount: CleanupOutcome.total(sizes), count: urls.count)
        if let recovery {
            let eligible = Set(recovery.flatMap(\.recoveryPaths))
            let count = urls.filter { eligible.contains($0) }.count
            Text("Recovery Center · \(count) of \(urls.count) eligible. Put Back requires a verified Trash receipt and an empty destination. Keep a backup. Emptying Trash ends recovery.")
                .foregroundStyle(.secondary).font(.callout)
        }
        paths(urls, recovery: recovery)
        actions("Move to Trash")
    }

    private func paths(_ urls: [URL], recovery: [InstalledApp]? = nil) -> some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 12) {
                ForEach(urls, id: \.self) { url in
                    HStack {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(shortPath(url)).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                            if let recovery {
                                let owner = recovery.first { $0.url == url || $0.extras.contains { $0.url == url } }
                                if owner?.recoveryPaths.contains(url) == true {
                                    Label("Eligible for Recovery Center", systemImage: "arrow.uturn.backward.circle")
                                        .font(.callout).foregroundStyle(.secondary)
                                } else {
                                    let reason = owner?.recoveryIssue ?? "The original location or file could not be verified."
                                    Label("Manual recovery in Finder. \(reason)", systemImage: "folder")
                                        .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                                }
                            }
                        }
                        Spacer()
                        RevealButton(url: url)
                    }
                }
            }.padding(12)
        }.frame(height: min(210, CGFloat(urls.count) * (recovery == nil ? 54 : 100) + 30)).panel(12)
    }

    @ViewBuilder private func actions(_ title: String, destructive: Bool = true, disabled: Bool = false) -> some View {
        if request.retry != nil {
            if let app = request.retry?.blocker {
                VStack(alignment: .leading, spacing: 5) {
                    Label("Open in \(app.name)", systemImage: "app.badge").font(.headline)
                    Text(verbatim: app.url.path).lineLimit(1).truncationMode(.middle).help(app.url.path)
                    Text("Save your work and leave this app open. TidyBeacon will request a normal quit, check the item again and try to reopen it even if cleanup stops. If you quit manually, cancel and review again.")
                        .fixedSize(horizontal: false, vertical: true)
                    Toggle("Allow \(app.name) to quit and reopen for this retry", isOn: $approveBlocker)
                }.font(.callout)
            }
            Toggle("I reviewed these items again.", isOn: $filesReviewed)
        }
        HStack {
            Spacer()
            Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
            Button(request.retry?.blocker == nil ? title : "Quit and Move to Trash", role: destructive ? .destructive : nil) {
                confirm(quitApps ? targets : [:], approveBlocker)
            }
                .buttonStyle(.borderedProminent).tint(destructive ? .red : .action)
                .disabled(disabled || request.splitRequired || (request.bulkCount > 1 && request.bulkCount > workspace.remainingCapacity) || (request.retry != nil && !filesReviewed) || (request.retry?.blocker != nil && !approveBlocker))
        }.controlSize(.large)
    }
}
