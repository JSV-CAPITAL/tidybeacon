import SwiftUI
import QuickLook
import CoveCore

extension SmartCleanup.Category {
    var reason: String {
        switch self {
        case .caches: "Temporary app files unchanged for 30 days. Apps may rebuild them."
        case .logs: "Diagnostic records at least 30 days old. Keep any needed for troubleshooting."
        case .copies, .personalCopies: "Check each retained path. Change which copy to keep in Scan Options before scanning."
        case .largeFiles: "Check each personal file. Large files and old files may still be useful."
        case .browser: "Saved web resources. Quit browsers first. Pages may load more slowly."
        case .installers: "Setup files at least a week old. Keep offline installers and eject mounted disks."
        case .advanced: "Quit affected apps and stop builds first. You may need to download files again. Check diagnostics before removal."
        case .xcode: "Quit Xcode and finish builds. Generated files may need rebuilding."
        case .mail: "Quit Mail and editors. These files could contain your only edits."
        }
    }
}

struct SmartSummary: View {
    let workspace: Workspace
    let care: CareReport
    private var report: SmartReport { care.smart }
    private var cleanup: SmartCleanup { care.cleanup }
    private var otherSkipped: [CareCheck] {
        care.checks.filter { check in
            if check.id == .developer { return check.status == .unavailable }
            return [.browser, .mail, .advanced].contains(check.id) && (check.status == .partial || check.status == .unavailable)
        }
    }

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private enum Tab: String, CaseIterable {
        case cleanup = "Cleanup", updates = "Updates", maintenance = "Maintenance", reports = "File reports"
    }
    @State private var tab = Tab.cleanup
    @State private var showSkipped = false
    @State private var expanded = Set<SmartCleanup.Category>()
    @State private var preview: URL?
    private var picked: [URL: Int64] { workspace.picks[.overview] ?? [:] }
    private var summaries: [CleanupSnapshot] { workspace.maintenance.summaries }
    private var snapshot: CleanupSnapshot? { summaries.first { $0.date == care.date } }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            summary
            if let note = workspace.previewNotice {
                Label(note, systemImage: "info.circle").font(.callout).foregroundStyle(.secondary)
            }
            if !care.options.isQuick {
                Picker("Review", selection: $tab) {
                    ForEach(Tab.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }.pickerStyle(.segmented).labelsHidden()
            }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 10) {
                    switch tab {
                    case .updates: CareUpdates(workspace: workspace)
                    case .maintenance: CareMaintenance(workspace: workspace)
                    case .cleanup:
                        let review = cleanup.review(remaining: workspace.maintenance.remainingGoal, selecting: picked)
                        PlannerPanel(workspace: workspace, care: care, selected: picked, review: review)
                        if cleanup.sections.isEmpty && !care.options.isQuick {
                            Text("Review updates or maintenance tasks above.").foregroundStyle(.secondary)
                        } else {
                            ForEach(review.ranked) { section in
                                suggestion(section)
                            }
                        }
                        protected
                        if care.options.isQuick {
                            ForEach(care.checks.filter { $0.category != .cleanup }) { check in
                                CheckRow(workspace: workspace, check: check)
                            }
                        }
                    case .reports:
                        Text("Individual file reports").font(.title2.bold()).padding(.top, 6)
                        Text("These reports have separate selections. Use Cleanup to include files in this run.")
                            .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        row(.cleanup, "Quick Cleanup", "Caches, logs and installers",
                            report.cleanup.groups.reduce(0) { $0 + $1.bytes }, report.cleanup.skipped) {
                            workspace.review(report.cleanup)
                        }
                        FolderCoverage(report: report)
                        if let files = report.downloads {
                            row(.downloads, "All downloads",
                                "\(files.files.count.formatted()) \(files.files.count == 1 ? "file" : "files") · Review by type or app",
                                files.files.reduce(0) { $0 + $1.allocated },
                                files.skipped) {
                                if let review = report.allDownloads { workspace.review(review) }
                            }
                        }
                        if let files = report.files {
                            row(.files, "Large or old files",
                                "\(report.largeOrOld.count.formatted()) \(report.largeOrOld.count == 1 ? "file" : "files") · At least 100 MB or 90 days old",
                                report.largeOrOld.bytes, files.skipped) {
                                workspace.review(files)
                            }
                        }
                        if let copies = report.duplicates {
                            row(.duplicates, "Exact duplicates",
                                "\(copies.groups.count.formatted()) \(copies.groups.count == 1 ? "group" : "groups") · one copy kept per group",
                                copies.groups.reduce(0) { $0 + copies.copySelection.savings(in: $1) }, copies.skipped) {
                                workspace.review(copies)
                            }
                        }
                        if let images = report.similar {
                            row(.similar, "Similar images",
                                "\(images.groups.count.formatted()) groups · Compare before choosing what to keep",
                                images.groups.reduce(0) { $0 + $1.bytes }, images.skipped) {
                                workspace.review(images)
                            }
                        }
                        row(.developer, "Xcode build data", "Generated folders with no changes for seven days",
                            report.xcode.reduce(0) { $0 + ($1.bytes ?? 0) }, report.xcodeSkipped) {
                            workspace.page = .developer
                        }
                    }
                }.padding(1)
            }.id(tab)
            let count = workspace.selectedTaskCount
            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    Text("\(count.formatted()) selected · \(bytes(picked.values.reduce(0, +))) to Trash")
                        .font(.headline).monospacedDigit()
                        .contentTransition(.numericText())
                        .animation(reduceMotion ? nil : .easeOut(duration: 0.2), value: picked.count)
                    let updates = workspace.selectedUpgrades.count
                    let maintenance = workspace.selectedHelpers.count + (workspace.refreshDefinitions ? 1 : 0)
                    Text(care.options.isQuick ? "Review your choices before moving anything to Trash."
                         : "\(updates) \(updates == 1 ? "app update" : "app updates") · \(maintenance) \(maintenance == 1 ? "maintenance task" : "maintenance tasks")")
                        .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                Spacer()
                Button("Search & Sort…") { workspace.openCareFiles() }
                    .disabled(cleanup.sections.isEmpty || workspace.locked)
                Button("Clear") { workspace.clearTaskSelection() }.disabled(count == 0 || workspace.locked)
                Button("Review Selected…") { workspace.reviewTasks() }
                    .buttonStyle(BeaconButton()).disabled(count == 0 || workspace.locked)
            }
        }
        .quickLookPreview($preview)
    }

    private var summary: some View {
        let partial = report.isPartial || !otherSkipped.isEmpty
        let tint: Color = partial ? .orange : .ocean
        let count = cleanup.count
        return HStack(spacing: 14) {
            Image(systemName: partial ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                .font(.system(size: 28)).foregroundStyle(tint)
                .frame(width: 54, height: 54).background(tint.opacity(0.12), in: Circle())
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text(count == 0 ? "No cleanup items" : "\(bytes(cleanup.bytes)) to review")
                    .font(.title.bold())
                Text(count == 0 ? "No files were moved." : "\(count.formatted()) \(count == 1 ? "item" : "items") · Each counted once")
                    .foregroundStyle(.secondary)
                if let prior = snapshot?.previous(in: summaries) {
                    let change = cleanup.bytes - prior.total.bytes
                    Text("\(change == 0 ? "No change" : bytes(abs(change)) + (change > 0 ? " more" : " less")) to review since \(prior.date.formatted(date: .abbreviated, time: .shortened))")
                        .font(.callout).foregroundStyle(.secondary)
                }
            }
            Spacer()
            VStack(alignment: .trailing, spacing: 5) {
                Text(partial ? "Partial file scan" : care.options.isQuick ? "Caches and logs checked" : "File checks complete")
                    .font(.headline)
                if partial {
                    Button("What was skipped?") { showSkipped = true }
                        .buttonStyle(.link).popover(isPresented: $showSkipped) { skippedChecks }
                } else {
                    Text(report.date.formatted(date: .abbreviated, time: .shortened)).foregroundStyle(.secondary)
                }
            }
        }
        .padding(16)
        .background(LinearGradient(colors: [tint.opacity(0.10), .clear], startPoint: .leading, endPoint: .trailing),
                    in: RoundedRectangle(cornerRadius: 16))
        .panel()
    }

    private var skippedChecks: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Skipped checks").font(.headline)
            Text(report.date.formatted(date: .abbreviated, time: .shortened)).foregroundStyle(.secondary)
            if report.cleanup.skipped > 0 {
                LabeledContent("Quick Cleanup", value: "\(report.cleanup.skipped.formatted()) skipped")
            }
            if let files = report.files {
                if files.skipped > 0 {
                    LabeledContent("File inventory", value: "\(files.skipped.formatted()) skipped")
                }
                if report.comparisonSkipped > 0 {
                    LabeledContent("Duplicate comparisons", value: "\(report.comparisonSkipped.formatted()) skipped")
                }
                if report.imageComparisonSkipped > 0 {
                    LabeledContent("Image comparisons", value: "\(report.imageComparisonSkipped.formatted()) skipped")
                }
            } else if !report.coverage.isEmpty {
                Text("No chosen folders were available. Check access and the Ignore List.")
            }
            if report.xcodeSkipped > 0 {
                LabeledContent("Xcode build data", value: "\(report.xcodeSkipped.formatted()) skipped")
            }
            ForEach(otherSkipped) { check in
                Text("\(check.title) · \(check.detail)")
            }
            Text("Open the individual reviews for details, then rescan.").foregroundStyle(.secondary)
        }.frame(width: 300, alignment: .leading).fixedSize(horizontal: false, vertical: true).padding(18)
    }

    private var protected: some View {
        VStack(alignment: .leading, spacing: 5) {
            Label("Protected from this plan", systemImage: "lock").font(.headline)
            Text("Ignored paths, device backups, Xcode archives and managed virtual disks are excluded. Similar images need a separate review.")
            if let copies = report.duplicates, !copies.groups.isEmpty {
                Text("At least one file stays in each of \(copies.groups.count.formatted()) exact duplicate groups.")
                let protected = copies.groups.filter { $0.copyProtection != nil }.count
                if protected > 0 {
                    Text("\(protected) groups have different or unverified metadata. Inspect them in File reports → Exact duplicates.")
                }
            }
            if !workspace.ignored.urls.isEmpty {
                Button("Review Ignore List") { workspace.page = .ignored }.buttonStyle(.link)
            }
        }.font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading).padding(14).panel(12)
    }

    @ViewBuilder private func suggestion(_ section: SmartCleanup.Section) -> some View {
        let kind = section.id
        let title = kind.rawValue
        let open = expanded.contains(kind)
        let selection = picked
        let count = selection.isEmpty ? 0 : section.items.reduce(0) { $0 + (selection[$1.url] == nil ? 0 : 1) }
        let all = count == section.items.count
        HStack(spacing: 14) {
            Button {
                var next = selection
                for file in section.items { next[file.url] = all ? nil : file.bytes }
                workspace.picks[.overview] = next
            } label: {
                Image(systemName: all ? "checkmark.square.fill" : count == 0 ? "square" : "minus.square.fill")
                    .font(.system(size: 17)).foregroundStyle(count == 0 ? Color.secondary : .ocean)
            }.buttonStyle(.plain)
                .accessibilityLabel("\(all ? "Deselect" : "Select") \(title)")
                .accessibilityValue("\(count) of \(section.items.count) selected")
            Button {
                if open { expanded.remove(kind) } else { expanded.insert(kind) }
            } label: {
                HStack(spacing: 12) {
                    Image(systemName: "chevron.right").frame(width: 12)
                        .font(.caption.bold()).foregroundStyle(.secondary)
                        .rotationEffect(.degrees(open ? 90 : 0))
                        .animation(reduceMotion ? nil : .easeOut(duration: 0.16), value: open)
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text(title).font(.headline)
                            Text(kind.recommended ? "Recommended" : "Review required")
                                .font(.caption.weight(.medium)).foregroundStyle(kind.recommended ? Color.ocean : .secondary)
                        }
                        Text(kind.reason)
                            .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        if let prior = snapshot?.previous(in: summaries, for: kind) {
                            let old = prior.amount(kind)
                            let change = section.items.count - (old?.count ?? 0)
                            if old == nil || change > 0 {
                                Text("\(old == nil ? "New category" : "\(change) more \(change == 1 ? "item" : "items")") since \(prior.date.formatted(date: .abbreviated, time: .shortened))")
                                    .font(.caption.weight(.medium)).foregroundStyle(Color.ocean)
                            }
                        }
                    }
                    Spacer()
                    if count > 0 { Text("\(count) selected").foregroundStyle(Color.ocean).font(.callout) }
                    VStack(alignment: .trailing, spacing: 4) {
                        Text(bytes(section.bytes)).fontWeight(.semibold).monospacedDigit()
                        Text("\(section.items.count.formatted()) \(section.items.count == 1 ? "item" : "items")")
                            .foregroundStyle(.secondary).font(.callout)
                    }
                }.contentShape(Rectangle())
            }.buttonStyle(.plain).accessibilityHint("Show or hide individual items")
        }.padding(.horizontal, 16).padding(.vertical, 10).frame(minHeight: 64).panel(12)
        if open {
            ForEach(section.items) { file in
                HStack(spacing: 12) {
                    Toggle("Select \(file.url.lastPathComponent)", isOn: Binding(get: {
                        workspace.picks[.overview]?[file.url] != nil
                    }, set: { on in
                        workspace.picks[.overview, default: [:]][file.url] = on ? file.bytes : nil
                    })).toggleStyle(.checkbox).labelsHidden()
                    VStack(alignment: .leading, spacing: 3) {
                        Text(file.title).fontWeight(.medium)
                        if let rule = file.ruleKind {
                            Text("\(rule.rawValue) · \(rule.confidence.rawValue) confidence").font(.caption).foregroundStyle(Color.ocean)
                        }
                        Text(shortPath(file.url)).foregroundStyle(.secondary).font(.callout)
                        if let keeper = file.keeper {
                            let reason = care.options.copySelection.reason(for: keeper)
                            Text("Keep · \(reason) · \(shortPath(keeper.url))").font(.callout).foregroundStyle(.secondary).help(keeper.url.path)
                        }
                    }.lineLimit(1).truncationMode(.middle).help(file.url.path)
                    Spacer()
                    Text(bytes(file.bytes)).monospacedDigit()
                    if file.keeper != nil || kind == .largeFiles, let item = file.previewFile { QuickLookButton(file: item, workspace: workspace, preview: $preview) }
                    InsightButton(url: file.url) { section.insight(for: file) }
                    RevealButton(url: file.url)
                }.padding(.leading, 46).padding(.trailing, 16).padding(.vertical, 4)
                Divider()
            }
        }
    }

    private func row(_ page: Page, _ title: String, _ detail: String, _ amount: Int64,
                     _ skipped: Int, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 14) {
                TileIcon(page: page)
                VStack(alignment: .leading, spacing: 5) {
                    Text(title).font(.headline)
                    Text(detail).foregroundStyle(.secondary).font(.callout)
                }
                Spacer()
                VStack(alignment: .trailing, spacing: 4) {
                    Text(bytes(amount)).monospacedDigit().fontWeight(.semibold)
                    if skipped > 0 {
                        Text("\(skipped.formatted()) skipped").foregroundStyle(.orange).font(.caption)
                    }
                }
                Image(systemName: "chevron.right").foregroundStyle(.secondary)
            }
            .padding(.horizontal, 16).frame(minHeight: 76).panel(12).contentShape(Rectangle())
        }.buttonStyle(.plain).accessibilityHint("Review scan results")
    }
}
