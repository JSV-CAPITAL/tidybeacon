import SwiftUI
import CoveCore

struct TrashReview: View {
    let workspace: Workspace
    var inventory = TrashInventory()
    @State private var revision = 0

    var body: some View {
        VStack(alignment: .leading, spacing: 15) {
            HStack {
                Text("Trash by volume").font(.title2.bold())
                Spacer()
                if workspace.receipts.contains(where: { $0.recovery != nil }) {
                    Button("View Activity") { workspace.page = .activity }
                }
                if revision > 0 {
                    Button { revision += 1 } label: { Label("Rescan", systemImage: "arrow.clockwise") }
                        .disabled(workspace.locked)
                }
            }
            Text("Review Trash on this Mac and supported external drives. Use Put Back in Activity for eligible files moved this session, or restore items in Finder. Emptying Trash in Finder permanently deletes files.")
                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if revision == 0 {
                ContentUnavailableView {
                    Label("See what’s still taking up space", systemImage: "trash")
                } description: {
                    Text("DiskCove reads names and sizes only. macOS may restrict access to Trash.")
                } actions: {
                    Button("Scan Trash") { revision += 1 }
                        .buttonStyle(.borderedProminent).controlSize(.large).disabled(workspace.locked)
                }
            } else {
                Inspection(title: "Measuring Trash…", load: { [inventory, ignored = workspace.ignored] in
                    try inventory.scan(ignoring: ignored)
                }) { report in
                    TrashResults(report: report)
                }.id(revision)
            }
        }
    }
}

private struct TrashResults: View {
    let report: TrashReport
    @State private var search = ""

    var body: some View {
        HStack {
            Text("\(bytes(report.bins.reduce(0) { $0 + $1.bytes })) measured").font(.headline).monospacedDigit()
            Spacer()
            TextField("Search items", text: $search).textFieldStyle(.roundedBorder).frame(width: 230)
        }
        if report.incompleteVolumes || report.bins.contains(where: \.unavailable) {
            Label("Some locations couldn’t be read. Check Trash in Finder or review Full Disk Access in System Settings.",
                  systemImage: "exclamationmark.triangle").foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                ForEach(report.bins) { bin in
                    let shown = bin.items.filter { search.isEmpty || $0.id.lastPathComponent.localizedCaseInsensitiveContains(search) }
                    HStack {
                        Label(bin.name, systemImage: bin.id.lastPathComponent == ".Trash" ? "house" : "externaldrive")
                            .lineLimit(1).font(.headline)
                        Spacer()
                        if bin.skipped > 0 { Text("\(bin.skipped.formatted()) skipped").foregroundStyle(.secondary) }
                        Text(bin.unavailable ? "Unavailable" : bytes(bin.bytes)).fontWeight(.semibold).monospacedDigit()
                    }.padding(.vertical, 14)
                    if shown.isEmpty && !bin.unavailable {
                        Text(search.isEmpty ? "No eligible items found" : "No matching items")
                            .foregroundStyle(.secondary).padding(.bottom, 14)
                    }
                    ForEach(shown) { item in
                        Divider()
                        HStack(spacing: 12) {
                            Image(systemName: item.folder ? "folder" : "doc").foregroundStyle(.secondary)
                                .frame(width: 20).accessibilityHidden(true)
                            Text(item.id.lastPathComponent).lineLimit(1).truncationMode(.middle).help(item.id.path)
                            Spacer()
                            Text(bytes(item.bytes)).monospacedDigit()
                            RevealButton(url: item.id)
                        }.frame(height: 47)
                    }
                    Divider()
                }
            }.padding(.horizontal, 16)
        }.panel()
        Text("Totals include all measured items, even when filtered. Linked, ignored and inaccessible entries are skipped. Shared blocks can affect actual savings.")
            .foregroundStyle(.secondary).font(.callout).fixedSize(horizontal: false, vertical: true)
    }
}
