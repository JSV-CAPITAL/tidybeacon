import SwiftUI
import CoveCore

struct RecoveryCenter: View {
    let workspace: Workspace
    let history: ActivityHistory
    @Binding var latestOnly: Bool
    @State private var revision = 0

    var body: some View {
        let latest = history.records.first { $0.kind == .trash }?.cleanupID
        let scope = latestOnly ? latest : nil
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Button { workspace.showingRecovery = false } label: { Label("Activity", systemImage: "chevron.left") }
                Spacer()
                if let scope {
                    Button("Review This Cleanup…") { workspace.reviewCleanup(scope) }
                        .disabled(workspace.locked || history.outstandingMoves(in: scope).isEmpty)
                } else {
                    Button("All Trash") { workspace.page = .trash }
                }
                Button("Recheck", systemImage: "arrow.clockwise") { revision += 1 }
                    .help("Clear the selection and recheck Trash and original locations.")
            }
            HStack {
                Label("Recovery Center", systemImage: "arrow.uturn.backward.circle").font(.title2.bold())
                Spacer()
                if latest != nil {
                    Picker("Show", selection: $latestOnly) {
                        Text("Latest cleanup").tag(true)
                        Text("All cleanups").tag(false)
                    }.labelsHidden().pickerStyle(.segmented).fixedSize()
                }
            }
            Text("Review files, eligible browser and desktop app caches, and Xcode build folders still in Trash. Emptying Trash ends recovery. Updates, settings changes and permanent removals can’t be undone here.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if let warning = history.warning {
                Label(warning, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Inspection(title: "Checking Trash and original locations…", load: { [history, ignored = workspace.ignored] in
                try RecoverySession.review(history, cleanupID: scope, ignoring: ignored)
            }) { sessions in
                if sessions.isEmpty {
                    ContentUnavailableView("No remaining moves to review", systemImage: "trash",
                        description: Text(scope == nil ? "Check Trash in Finder for items without a saved record." :
                                            "Choose All cleanups to review earlier moves."))
                } else {
                    RecoveryRows(workspace: workspace, sessions: sessions)
                }
            }.id(scope).id(revision)
        }
    }
}

private struct RecoveryRows: View {
    let workspace: Workspace
    let sessions: [RecoverySession]
    @State private var selected: [String: UUID] = [:]

    var body: some View {
        let eligible = sessions.flatMap { $0.items.compactMap(\.ready) }
        let unique = Set(eligible.map(\.destinationKey)).count == eligible.count
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0, pinnedViews: [.sectionHeaders]) {
                ForEach(sessions) { session in
                    Section {
                        ForEach(session.items) { item in
                            Divider()
                            row(item)
                        }
                    } header: {
                        header(session)
                    }
                }
            }
        }.panel().clipShape(RoundedRectangle(cornerRadius: 16))
        if !unique {
            Label("Some versions share a destination. Choose one per location. Deselect a version to choose another.",
                  systemImage: "doc.on.doc").font(.callout).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        HStack {
            Button("Select All Eligible") {
                selected = Dictionary(eligible.map { ($0.destinationKey, $0.id) }, uniquingKeysWith: { first, _ in first })
            }.disabled(!unique || selected.count == eligible.count)
            Button("Clear") { selected.removeAll() }.disabled(selected.isEmpty)
            Spacer()
            Button("Review Put Back (\(selected.count.formatted()))…") {
                review(eligible.filter { selected[$0.destinationKey] == $0.id })
            }.buttonStyle(.borderedProminent).disabled(selected.isEmpty || workspace.locked)
        }
    }

    private func header(_ session: RecoverySession) -> some View {
        let ready = session.items.compactMap(\.ready)
        let unavailable = session.items.count - ready.count
        return HStack {
            VStack(alignment: .leading, spacing: 3) {
                if session.id != nil {
                    Text("Cleanup · \(session.date.formatted(date: .abbreviated, time: .standard))")
                } else {
                    Text("Earlier ungrouped items")
                }
                Text("\(ready.count.formatted()) eligible · \(unavailable.formatted()) unavailable")
                    .font(.callout).foregroundStyle(.secondary).monospacedDigit()
            }.font(.headline)
            Spacer()
            if let id = session.id {
                Button("Review Trash…") { workspace.reviewCleanup(id) }
                    .disabled(workspace.locked || !selected.isEmpty)
                    .help("Review only verified items from this cleanup.")
            }
            if session.id != nil && !ready.isEmpty && Set(ready.map(\.destinationKey)).count == ready.count {
                Button("Undo Cleanup…") { review(ready) }
                    .disabled(workspace.locked || !selected.isEmpty)
                    .help("Review every eligible item from this cleanup. Clear individual selections first.")
            }
        }.padding(.horizontal, 16).padding(.vertical, 11).background(.regularMaterial)
    }

    private func row(_ item: RecoverySession.Item) -> some View {
        HStack(alignment: .top, spacing: 12) {
            if let receipt = item.ready {
                let key = receipt.destinationKey
                Toggle("Select \(item.record.title)", isOn: Binding(
                    get: { selected[key] == receipt.id },
                    set: { selected[key] = $0 ? receipt.id : nil }
                )).labelsHidden().toggleStyle(.checkbox)
                    .disabled(selected[key] != nil && selected[key] != receipt.id)
            } else {
                Image(systemName: "lock").foregroundStyle(.secondary).accessibilityLabel("Unavailable")
            }
            VStack(alignment: .leading, spacing: 5) {
                HStack {
                    Text(verbatim: item.record.title).font(.headline).lineLimit(1).truncationMode(.middle)
                        .help(item.record.title)
                    Spacer()
                    if let size = item.record.bytes { Text(bytes(size)).monospacedDigit().fixedSize() }
                    if item.record.cleanupID == nil {
                        Text(item.record.date, format: .dateTime.month().day().year().hour().minute())
                            .font(.callout).foregroundStyle(.secondary)
                    }
                    if let receipt = item.ready { RevealButton(url: receipt.trashed) }
                }
                if let receipt = item.record.recovery {
                    RecoveryPaths(receipt: receipt)
                } else if let path = item.record.detail {
                    Text(verbatim: path).font(.callout).foregroundStyle(.secondary).textSelection(.enabled)
                }
                if let reason = item.unavailable {
                    Text(reason).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }
        }.padding(.horizontal, 16).padding(.vertical, 12)
    }

    private func review(_ receipts: [TrashRecovery]) {
        guard !workspace.locked, !receipts.isEmpty,
              Set(receipts.map(\.destinationKey)).count == receipts.count else { return }
        workspace.toolRequest = ToolRequest(action: .restore(receipts))
    }
}

struct RecoveryPaths: View {
    let receipt: TrashRecovery

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Label("From Trash · \(shortPath(receipt.trashed))", systemImage: receipt.isFolder ? "folder" : "doc")
                .foregroundStyle(.secondary)
            Label("Restore to · \(shortPath(receipt.original))", systemImage: "arrow.uturn.backward")
        }
        .font(.callout).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
    }
}
