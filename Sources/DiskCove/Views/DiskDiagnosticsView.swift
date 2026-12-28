import CoveCore
import SwiftUI

struct DiskDiagnosticsView: View {
    let metrics: Metrics
    @Environment(Workspace.self) private var workspace
    @State private var revision = 0

    var body: some View {
        Inspection(title: "Reading startup disk details…", load: { try DiskDiagnostics.read() }) { disk in
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    HStack {
                        Text("Startup disk").font(.title2.bold())
                        Spacer()
                        Text(disk.date, style: .time).foregroundStyle(.secondary)
                        Button { revision += 1 } label: { Label("Refresh", systemImage: "arrow.clockwise") }
                    }
                    capacity(disk)
                    health(disk)
                    investigation
                    snapshots(disk)
                }.padding(1)
            }.onAppear { metrics.health.driveReading = MacHealth.drive(disk.stores.map(\.status), at: disk.date) }
        }.id(revision)
    }

    private func capacity(_ disk: DiskDiagnostics) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label("APFS container · \(disk.container)", systemImage: "internaldrive")
                Spacer()
                Text("\(bytes(disk.capacity)) total")
            }.font(.headline)
            ProgressView(value: Double(disk.allocated), total: Double(disk.capacity))
                .tint(.ocean).accessibilityLabel("Allocated storage")
            HStack {
                Text("\(bytes(disk.allocated)) allocated")
                Spacer()
                Text("\(bytes(disk.free)) free").fontWeight(.semibold)
            }
            if let available = disk.available {
                LabeledContent("Available for important files", value: bytes(available))
            }
            Text("Free space is shared by these volumes. macOS estimates what’s available for important files separately. That estimate can include purgeable caches and other space macOS can release. Don’t add it to free space.")
                .font(.callout).foregroundStyle(.secondary)
            Divider()
            DisclosureGroup("Volume breakdown · \(disk.volumes.count)") {
                VStack(spacing: 10) {
                    ForEach(disk.volumes) { volume in
                        HStack {
                            Text(volume.name).lineLimit(1).truncationMode(.middle).help(volume.name)
                            Text(([volume.id] + volume.roles).joined(separator: " · "))
                                .font(.callout).foregroundStyle(.secondary)
                            Spacer()
                            Text(volume.allocated.map(bytes) ?? "Unavailable")
                        }
                    }
                    if let rest = disk.unattributed {
                        LabeledContent("Outside reported volume totals", value: bytes(rest))
                        Text("This can include APFS metadata. It isn’t a cleanup estimate.")
                            .frame(maxWidth: .infinity, alignment: .leading)
                    } else {
                        Text("Volume totals are incomplete or overlap. The remaining amount can’t be calculated.")
                    }
                }.font(.callout).padding(.top, 8)
            }
        }.monospacedDigit().fixedSize(horizontal: false, vertical: true).padding(16).panel()
    }

    private func health(_ disk: DiskDiagnostics) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            Label("Drive health", systemImage: "heart.text.square").font(.headline)
            if disk.stores.isEmpty {
                Text("Physical drive information is unavailable.")
            }
            ForEach(disk.stores) { store in
                HStack {
                    Text("Physical store · \(store.id)")
                    Spacer()
                    Text("SMART · \(store.status.rawValue)")
                        .foregroundStyle(store.status == .failing ? Color.orange : .primary)
                }
            }
            if disk.stores.contains(where: { $0.status == .failing }) {
                Label("macOS reports a failing drive. Back up your files and arrange service before cleanup.",
                      systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
            } else {
                Text("SMART is the drive’s self-reported status. Some devices don’t expose it. Keep a current backup even when the status is verified.")
                    .font(.callout).foregroundStyle(.secondary)
            }
        }.fixedSize(horizontal: false, vertical: true).padding(16).panel()
    }

    private var investigation: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("Where did the space go?", systemImage: "magnifyingglass").font(.headline)
            if let map = workspace.exploration, map.root.path == "/", let used = map.used {
                let difference = used - map.measured
                Text(difference >= 0 ? "\(bytes(difference)) outside the measured file total" :
                    "Measured files exceeded reported usage by \(bytes(-difference))")
                    .fontWeight(.medium)
                Text("Space Explorer · \(map.date.formatted()) · \(bytes(map.measured)) measured · \(map.skipped) skipped · \(map.ignored) ignored · \(map.protected) protected")
                    .font(.callout).foregroundStyle(.secondary)
            } else {
                Text("Scan the startup disk in Space Explorer to compare measured files with reported usage. macOS may ask for access.")
            }
            Text("Other volumes, protected files and snapshots can leave gaps. Shared blocks can also make file totals look larger. Check the largest folders before deciding what to remove.")
                .font(.callout).foregroundStyle(.secondary)
            if let growth = metrics.trends.growth, growth.unexplained > 0 {
                Text("\(bytes(growth.unexplained)) of the recent drop on your home volume is unexplained by tracked folders. Review recent disk writers in Storage.")
                    .foregroundStyle(.orange)
            }
            HStack {
                if workspace.explorerSelection.count == 0 {
                    Button("Scan Startup Disk") { workspace.explore(SpaceInventory.startup) }
                }
                Button("Space Explorer") { workspace.page = .space }
                Button("Storage History") { workspace.monitorTab = .storage }
                Button("Review Trash") { workspace.page = .trash }
            }.disabled(workspace.locked)
        }.fixedSize(horizontal: false, vertical: true).padding(16).panel()
    }

    private func snapshots(_ disk: DiskDiagnostics) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label("Local snapshots", systemImage: "clock.arrow.circlepath").font(.headline)
                Spacer()
                Button("Open Disk Utility") {
                    if !NSWorkspace.shared.open(URL(filePath: "/System/Applications/Utilities/Disk Utility.app")) {
                        workspace.error = "Couldn’t open Disk Utility. Find it in Applications → Utilities."
                    }
                }
            }
            snapshotList("Data", disk.dataSnapshots)
            snapshotList("System", disk.systemSnapshots)
            Text("Time Machine normally frees local snapshots as space is needed. Snapshots can share data with live files. Counts and purgeable flags don’t tell you how much space deleting one would free. TidyBeacon leaves snapshots in place.")
                .font(.callout).foregroundStyle(.secondary)
        }.fixedSize(horizontal: false, vertical: true).padding(16).panel()
    }

    @ViewBuilder private func snapshotList(_ volume: String, _ items: [DiskDiagnostics.Snapshot]?) -> some View {
        if let items {
            if items.isEmpty {
                LabeledContent(volume, value: "No snapshots")
            } else {
                let backups = items.filter(\.timeMachine).count
                DisclosureGroup("\(volume) · \(backups) Time Machine · \(items.count - backups) other") {
                    ForEach(items) { item in
                        HStack {
                            Text(item.id).lineLimit(1).truncationMode(.middle).textSelection(.enabled).help(item.id)
                            Spacer()
                            if let purgeable = item.purgeable {
                                Text(purgeable ? "Purgeable" : "Not purgeable").foregroundStyle(.secondary)
                            }
                        }.font(.callout)
                    }
                }
            }
        } else {
            LabeledContent(volume, value: "Snapshot list unavailable").foregroundStyle(.secondary)
        }
    }
}
