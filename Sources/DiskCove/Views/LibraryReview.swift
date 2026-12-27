import SwiftUI
import CoveCore

struct LibraryReview: View {
    let workspace: Workspace
    @State private var replacing = false

    var body: some View {
        if let scan = workspace.libraryScan {
            VStack(alignment: .leading, spacing: 14) {
                HStack {
                    Text("\(scan.groups.count.formatted()) groups · \(scan.examined.formatted()) checked").font(.headline)
                    Text("· \(scan.skipped.formatted()) skipped").foregroundStyle(.secondary)
                        .help("Unavailable local previews, unsupported and low-detail images are skipped.")
                    Spacer()
                    Button("Close Results") {
                        workspace.libraryScan = nil
                        workspace.libraryPicks.removeAll()
                    }.disabled(workspace.locked)
                    Button("Rescan") {
                        if workspace.libraryPicks.isEmpty { workspace.scanLibrary() }
                        else { replacing = true }
                    }.disabled(workspace.locked)
                }
                if scan.limited || scan.truncated {
                    Label(scan.limited ? "Limited Photos access. Only allowed photos within the scan limit were checked."
                          : "Only the newest 10,000 accessible images were checked.", systemImage: "info.circle")
                        .foregroundStyle(.secondary).font(.callout)
                }
                if scan.groups.isEmpty {
                    ContentUnavailableView("No similar groups in the images checked", systemImage: "photo.stack",
                        description: Text("Photos without a usable local preview are skipped. Library scans never request iCloud downloads."))
                } else {
                    PhotoGallery(workspace: workspace, groups: scan.groups, library: true)
                    HStack {
                        VStack(alignment: .leading, spacing: 3) {
                            Text("\(workspace.libraryPicks.count.formatted()) selected in Photos").font(.headline)
                            Text("Sizes reflect media, not local savings. Removals can sync across devices.")
                                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        }
                        Spacer()
                        Button("Clear") { workspace.libraryPicks.removeAll() }.disabled(workspace.libraryPicks.isEmpty)
                        Button("Review Removal…") { workspace.reviewingPhotos = true }
                            .buttonStyle(.borderedProminent).controlSize(.large)
                            .disabled(workspace.libraryPicks.isEmpty || workspace.locked)
                    }
                }
            }.id(scan.date)
            .confirmationDialog("Rescan and clear your photo selections?", isPresented: $replacing, titleVisibility: .visible) {
                Button("Rescan") { workspace.scanLibrary() }
                Button("Cancel", role: .cancel) {}
            }
        } else {
            VStack(spacing: 16) {
                ScanEmblem(symbol: Page.photos.icon)
                Text("Find similar photos and screenshots").font(.title.bold())
                Text("Compare local previews from up to 10,000 recent images in Apple Photos. Favorites, edits, Live Photos and other protected images stay in place.")
                    .frame(maxWidth: 435)
                Text("Photos may ask for read and write access. Nothing changes until you review and confirm. Removing a photo can affect every device using iCloud Photos.")
                    .foregroundStyle(.secondary).frame(maxWidth: 435)
                Button("Scan Apple Photos") { workspace.scanLibrary() }
                    .buttonStyle(BeaconButton()).controlSize(.large).disabled(workspace.locked)
                Label("No iCloud downloads requested", systemImage: "lock").font(.callout).foregroundStyle(.secondary)
                Button("Compare a local folder instead") { workspace.page = .similar }.buttonStyle(.link)
            }.multilineTextAlignment(.center).lineSpacing(3).frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}

struct LibraryConfirmation: View {
    let workspace: Workspace
    let scan: LibraryScan
    let ids: Set<String>
    @State private var acknowledged = false
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let groups = scan.groups.filter { group in group.contains { $0.asset.map { ids.contains($0.id) } == true } }
        VStack(alignment: .leading, spacing: 14) {
            Text("Remove \(ids.count.formatted()) from Apple Photos?").font(.title2.bold())
            Text("With iCloud Photos, removal syncs to your other devices. To recover photos, check Recently Deleted in Photos. TidyBeacon cannot restore them from Trash or Recovery Center.")
                .fixedSize(horizontal: false, vertical: true)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 12) {
                    ForEach(groups.indices, id: \.self) { index in
                        Text("Group \(index + 1)").font(.headline)
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 172), spacing: 12)], spacing: 14) {
                            ForEach(groups[index]) { item in
                                let remove = item.asset.map { ids.contains($0.id) } == true
                                VStack(alignment: .leading, spacing: 6) {
                                    PhotoPreview(file: item, large: false)
                                    Text(item.name).lineLimit(1).truncationMode(.middle).help(item.name)
                                    Label(remove ? "Remove" : "Keep", systemImage: remove ? "trash" : "checkmark.circle")
                                        .foregroundStyle(remove ? Color.red : Color.ocean)
                                }
                            }
                        }
                        Divider()
                    }
                }.padding(12)
            }.frame(height: 310).panel()
            Toggle("I understand these photos may be removed from all synced devices.", isOn: $acknowledged)
                .toggleStyle(.checkbox)
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Remove from Photos", role: .destructive) {
                    workspace.removePhotos(ids, from: scan)
                }.disabled(!acknowledged || ids.isEmpty || ids != workspace.libraryPicks)
            }
        }.padding(22).frame(width: 664)
    }
}
