import SwiftUI
import CoveCore

struct CleanupCompletion: View {
    let workspace: Workspace
    let history: ActivityHistory
    let session: CleanupSession
    @Binding var latestOnly: Bool
    @State private var details = false

    var body: some View {
        let remaining = history.outstandingMoves(in: session.id)
        let receipts = remaining.compactMap(\.recovery).count
        let unverified = remaining.count - receipts
        let failed = workspace.lastRun?.failed ?? workspace.lastOutcome?.failed ?? 0
        let skipped = workspace.lastRun?.skipped ?? workspace.lastOutcome?.skipped ?? 0
        let followUp = workspace.lastRun?.outstanding ?? []
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label(title, systemImage: failed + skipped > 0 ? "exclamationmark.circle" : "checkmark.circle")
                    .font(.title3.bold())
                Spacer()
                if !followUp.isEmpty {
                    Button("Follow Up") { details.toggle() }
                        .popover(isPresented: $details) {
                            Text(followUp.joined(separator: "\n")).padding(16).frame(width: 320)
                        }
                }
                Button { dismiss() } label: { Image(systemName: "xmark") }
                    .buttonStyle(.borderless).accessibilityLabel("Dismiss results")
            }
            if failed + skipped > 0 {
                Text("\(failed) failed · \(skipped) skipped. Review Activity for details.").foregroundStyle(.orange)
            }
            if let run = workspace.lastRun, run.updated + run.maintained > 0 {
                Text("\(run.updated) apps updated · \(run.maintained) maintenance tasks completed")
            }
            HStack(spacing: 14) {
                metric("Free before", session.before.map { bytes($0.free) })
                metric("Free after", session.after.map { bytes($0.free) })
                metric("Net change", session.change.map { ($0 > 0 ? "+" : $0 < 0 ? "−" : "") + bytes(abs($0)) })
                Spacer(minLength: 0)
                Button("Check Space Again") {
                    workspace.maintenance.refreshGoal()
                    workspace.cleanupSession?.measure(workspace.maintenance.goalDisk?.reading)
                }
            }
            Text("Free space includes other disk activity. Moving files to Trash usually leaves their space in use.")
                .font(.callout).foregroundStyle(.secondary)
            if let needed = workspace.maintenance.remainingGoal, needed > 0 {
                Text(receipts > 0
                     ? "Next, review this cleanup’s Trash receipts and check space again. Deletion needs a separate confirmation."
                     : "Choose Continue Goal above to look for additional candidates in a new scan.")
                    .font(.callout).foregroundStyle(Color.ocean).fixedSize(horizontal: false, vertical: true)
            }
            if unverified > 0 {
                Text("\(unverified) without a receipt. Check Finder for these items.").font(.callout).foregroundStyle(.secondary)
            }
            if receipts > 0 {
                HStack {
                    Button("Review This Cleanup…") { workspace.reviewCleanup(session.id) }
                        .buttonStyle(.borderedProminent).tint(.action)
                    Button("Undo Cleanup…") { latestOnly = true; workspace.showingRecovery = true }
                    Button("Keep in Trash") { dismiss() }
                    Spacer()
                    Text("\(receipts) to recheck").font(.callout).foregroundStyle(.secondary)
                }
            }
        }.fixedSize(horizontal: false, vertical: true)
            .padding(16).panel().tint(.ocean).disabled(workspace.locked)
    }

    private var title: String {
        let outcome = workspace.lastOutcome
        let count = workspace.lastRun?.moved ?? outcome?.completed ?? 0
        if count == 0 { return "No changes confirmed" }
        let action = switch outcome?.kind {
        case .permanent: "permanently deleted"
        case .restore: "put back"
        default: "moved to Trash"
        }
        let size = (workspace.lastRun?.allocation ?? outcome?.amount).map { " · " + bytes($0) } ?? ""
        return "\(count) \(count == 1 ? "item" : "items") \(action)" + size
    }

    private func metric(_ label: String, _ value: String?) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(label).foregroundStyle(.secondary).font(.callout)
            Text(value ?? "Unavailable").font(.headline).monospacedDigit()
        }.frame(maxWidth: .infinity, alignment: .leading)
    }

    private func dismiss() {
        workspace.cleanupSession = nil
        workspace.lastRun = nil
        workspace.lastOutcome = nil
    }
}
