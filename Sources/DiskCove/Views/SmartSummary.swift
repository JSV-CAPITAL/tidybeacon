import SwiftUI
import QuickLook
import CoveCore

struct SmartSummary: View {
    let workspace: Workspace
    let report: SmartReport

    private var partial: Bool {
        report.cleanup.skipped > 0 || (report.duplicates?.skipped ?? 1) > 0 || report.xcodeSkipped > 0
    }

    @State private var expanded = Set<Kind>()
    @State private var preview: URL?
    private var picked: [URL: Int64] { workspace.picks[.overview] ?? [:] }

    var body: some View {
        let total = report.suggestions.reduce(0) { $0 + $1.bytes }
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 14) {
                Image(systemName: partial ? "exclamationmark.circle.fill" : "checkmark.circle.fill")
                    .font(.system(size: 32)).foregroundStyle(partial ? Color.orange : .teal)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 4) {
                    Text(report.suggestions.isEmpty ? "No suggested cleanup" : "\(bytes(total)) to review")
                        .font(.title.bold())
                    Text(partial ? "Some items couldn’t be checked. See scan details below." : "Scan complete · Each suggested file is counted once.")
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Text(report.date.formatted(date: .omitted, time: .shortened)).foregroundStyle(.secondary)
            }.padding(16).panel()
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 10) {
                    if !report.suggestions.isEmpty {
                        HStack {
                            Text("Suggested cleanup").font(.title2.bold())
                            Spacer()
                            Button("Select All Suggestions") {
                                var next = [URL: Int64]()
                                for section in report.suggestions {
                                    for file in section.files { next[file.url] = file.allocated }
                                }
                                workspace.picks[.overview] = next
                            }.disabled(workspace.locked)
                        }
                        ForEach(report.suggestions) { section in
                            suggestion(section)
                        }
                    }
                    Text("All scan results").font(.title2.bold()).padding(.top, 6)
                    Text("These reviews have separate selections. The same file can appear in multiple results.")
                        .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    row(.cleanup, "Quick Cleanup", "Caches, logs and installers",
                        report.cleanup.groups.reduce(0) { $0 + $1.bytes }, report.cleanup.skipped) {
                        workspace.review(report.cleanup)
                    }
                    if let files = report.downloads, let copies = report.duplicates {
                        row(.downloads, "All downloads",
                            "\(files.files.count.formatted()) \(files.files.count == 1 ? "file" : "files") · Review by type",
                            files.files.reduce(0) { $0 + $1.allocated },
                            files.skipped) {
                            if let review = report.allDownloads { workspace.review(review) }
                        }
                        row(.files, "Large or old downloads",
                            "\(report.largeOrOld.count.formatted()) \(report.largeOrOld.count == 1 ? "file" : "files") · At least 100 MB or 90 days old",
                            report.largeOrOld.bytes, files.skipped) {
                            workspace.review(files)
                        }
                        row(.duplicates, "Duplicates in Downloads",
                            "\(copies.groups.count.formatted()) \(copies.groups.count == 1 ? "group" : "groups") · one copy kept per group",
                            copies.groups.reduce(0) { $0 + CopySelection.oldest.savings(in: $1) }, copies.skipped) {
                            workspace.review(copies)
                        }
                    } else {
                        Label("Downloads unavailable or excluded. Check folder access and rescan.", systemImage: "folder.badge.questionmark")
                            .frame(maxWidth: .infinity, alignment: .leading).padding(18).panel()
                    }
                    row(.developer, "Xcode build data", "Generated folders with no changes for seven days",
                        report.xcode.reduce(0) { $0 + ($1.bytes ?? 0) }, report.xcodeSkipped) {
                        workspace.page = .developer
                    }
                }.padding(1)
            }
            if !report.suggestions.isEmpty {
                HStack {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("\(picked.count.formatted()) selected · \(bytes(picked.values.reduce(0, +)))").font(.headline)
                        Text("Review paths and retained copies before moving files to Trash.")
                            .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer()
                    Button("Clear") { workspace.picks[.overview] = nil }.disabled(picked.isEmpty)
                    Button("Review Selection…") {
                        workspace.plan = TrashPlan(smart: report, selection: Set(picked.keys))
                        if workspace.plan == nil { workspace.error = "This selection is out of date. Please rescan." }
                    }.buttonStyle(.borderedProminent).controlSize(.large).disabled(picked.isEmpty || workspace.locked)
                }
            }
        }
        .quickLookPreview($preview)
    }

    @ViewBuilder private func suggestion(_ section: SmartReport.Suggestion) -> some View {
        let kind = section.id
        let title = kind == .copies ? "Extra copies in Downloads" : kind.rawValue
        let open = expanded.contains(kind)
        let selection = picked
        let count = selection.isEmpty ? 0 : section.files.reduce(0) { $0 + (selection[$1.url] == nil ? 0 : 1) }
        let all = count == section.files.count
        HStack(spacing: 14) {
            Button {
                var next = selection
                for file in section.files { next[file.url] = all ? nil : file.allocated }
                workspace.picks[.overview] = next
            } label: {
                Image(systemName: all ? "checkmark.square.fill" : count == 0 ? "square" : "minus.square.fill")
                    .font(.system(size: 17)).foregroundStyle(count == 0 ? Color.secondary : .ocean)
            }.buttonStyle(.plain)
                .accessibilityLabel("\(all ? "Deselect" : "Select") \(title)")
                .accessibilityValue("\(count) of \(section.files.count) selected")
            Button {
                if open { expanded.remove(kind) } else { expanded.insert(kind) }
            } label: {
                HStack(spacing: 12) {
                    Image(systemName: open ? "chevron.down" : "chevron.right").frame(width: 12)
                        .font(.caption.bold()).foregroundStyle(.secondary)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(title).font(.headline)
                        Text(kind == .copies ? "Keep the earliest modification date in each group." : "Last modified at least 30 days ago.")
                            .font(.callout).foregroundStyle(.secondary)
                    }
                    Spacer()
                    if count > 0 { Text("\(count) selected").foregroundStyle(Color.ocean).font(.callout) }
                    VStack(alignment: .trailing, spacing: 4) {
                        Text(bytes(section.bytes)).fontWeight(.semibold).monospacedDigit()
                        Text("\(section.files.count.formatted()) \(section.files.count == 1 ? "file" : "files")")
                            .foregroundStyle(.secondary).font(.callout)
                    }
                }.contentShape(Rectangle())
            }.buttonStyle(.plain).accessibilityHint("Show or hide individual files")
        }.padding(.horizontal, 16).frame(minHeight: 64).panel(12)
        if open {
            ForEach(section.files) { file in
                HStack(spacing: 12) {
                    Toggle("Select \(file.url.lastPathComponent)", isOn: Binding(get: {
                        workspace.picks[.overview]?[file.url] != nil
                    }, set: { on in
                        workspace.picks[.overview, default: [:]][file.url] = on ? file.allocated : nil
                    })).toggleStyle(.checkbox).labelsHidden()
                    VStack(alignment: .leading, spacing: 3) {
                        Text(file.url.lastPathComponent).fontWeight(.medium)
                        Text(shortPath(file.url.deletingLastPathComponent())).foregroundStyle(.secondary).font(.callout)
                        if let keeper = section.keepers[file.url] {
                            Text("Keep · \(shortPath(keeper.url))").font(.callout).foregroundStyle(.secondary).help(keeper.url.path)
                        }
                    }.lineLimit(1).truncationMode(.middle).help(file.url.path)
                    Spacer()
                    Text(bytes(file.allocated)).monospacedDigit()
                    if kind == .copies { QuickLookButton(file: file, workspace: workspace, preview: $preview) }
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
