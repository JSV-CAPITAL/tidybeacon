import SwiftUI
import CoveCore

struct SmartSummary: View {
    let workspace: Workspace
    let report: SmartReport

    private var partial: Bool {
        report.cleanup.skipped > 0 || (report.duplicates?.skipped ?? 1) > 0 || report.xcodeSkipped > 0
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 14) {
                Image(systemName: partial ? "exclamationmark.circle.fill" : "checkmark.circle.fill")
                    .font(.system(size: 32)).foregroundStyle(partial ? Color.orange : .teal)
                VStack(alignment: .leading, spacing: 4) {
                    Text(partial ? "Some items couldn’t be checked" : "Scan complete").font(.title2.bold())
                    Text("Review each area before choosing what to move to Trash.").foregroundStyle(.secondary)
                }
                Spacer()
                Text(report.date.formatted(date: .omitted, time: .shortened)).foregroundStyle(.secondary)
            }.padding(18).panel()
            Text("Items to review").font(.title2.bold())
            ScrollView {
                VStack(spacing: 10) {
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
                            copies.groups.reduce(0) { $0 + $1.bytes - $1.files[0].allocated }, copies.skipped) {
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
            Text("Categories can overlap. Sizes show allocated storage. No files have been selected or moved by Smart Scan.")
                .foregroundStyle(.secondary).font(.callout).fixedSize(horizontal: false, vertical: true)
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
