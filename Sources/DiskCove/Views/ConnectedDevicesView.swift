import CoveCore
import SwiftUI

struct DeviceSummary: View {
    let monitor: DeviceMonitor
    let locked: Bool
    let open: () -> Void

    var body: some View {
        Button(action: open) {
            HStack {
                Label("Devices", systemImage: "externaldrive")
                Spacer()
                if let drive = monitor.drives?.first(where: \.lowSpace) {
                    Text("\(drive.name) · Low space").foregroundStyle(.orange)
                } else if let low = monitor.accessories?.first(where: \.lowBattery), let level = low.percent {
                    Text("\(low.name) · \(level)%").foregroundStyle(.orange)
                } else if monitor.updated == nil {
                    Text("Checking…").foregroundStyle(.secondary)
                } else if let drives = monitor.drives, let accessories = monitor.accessories {
                    let volumes = drives.count == 1 ? "1 volume" : "\(drives.count) volumes"
                    let inputs = accessories.count == 1 ? "1 accessory" : "\(accessories.count) accessories"
                    Text("\(volumes) · \(inputs)").foregroundStyle(.secondary)
                } else {
                    Text("Limited readings").foregroundStyle(.secondary)
                }
                Image(systemName: "chevron.right").font(.caption).foregroundStyle(.secondary)
            }.lineLimit(1).truncationMode(.middle).contentShape(Rectangle())
        }
        .buttonStyle(.plain).disabled(locked).help("Open connected devices")
    }
}

struct ConnectedDevicesView: View {
    let metrics: Metrics
    @Environment(Workspace.self) private var workspace
    @State private var candidate: ConnectedDrive?
    @State private var checking = false
    @State private var problem: String?
    private var monitor: DeviceMonitor { metrics.devices }
    private var locked: Bool { workspace.locked || monitor.ejecting != nil || checking }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                HStack {
                    Text("Connected devices").font(.title2.bold())
                    Spacer()
                    if let date = monitor.updated {
                        Text("Checked \(date.formatted(date: .omitted, time: .standard))")
                            .monospacedDigit().foregroundStyle(.secondary)
                    }
                    Button { problem = nil; monitor.dismissResult(); monitor.refresh() } label: {
                        Label("Refresh", systemImage: "arrow.clockwise")
                    }.disabled(monitor.refreshing)
                }
                if let ejecting = monitor.ejecting {
                    ProgressView("Ejecting \(ejecting.name)…").controlSize(.small)
                } else if let problem = problem ?? monitor.problem {
                    Label(problem, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                } else if let message = monitor.message {
                    Label(message, systemImage: "checkmark.circle").foregroundStyle(Color.ocean)
                }
                if monitor.updated == nil {
                    ProgressView("Checking connected devices…")
                } else {
                    volumes
                    accessories
                }
                alerts
            }.padding(1)
        }
        .onAppear { monitor.refresh() }
        .alert("Eject the disk containing \(candidate?.name ?? "this volume")?",
               isPresented: Binding(get: { candidate != nil }, set: { if !$0 { candidate = nil } }),
               presenting: candidate) { drive in
            Button("Cancel", role: .cancel) {}
            Button("Eject Disk") {
                guard !locked else { return }
                problem = nil
                monitor.eject(drive)
            }.disabled(locked)
        } message: { drive in
            Text("macOS will try to unmount all volumes on this disk, including \(drive.name). Save your work and finish transfers first. Wait for confirmation before unplugging the disk.")
        }
    }

    private var volumes: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("External volumes", systemImage: "externaldrive").font(.headline)
            if let drives = monitor.drives {
                if drives.isEmpty {
                    Text("No supported external volumes are visible. Connect a local drive and make sure it appears in Finder.")
                        .foregroundStyle(.secondary)
                }
                ForEach(drives) { drive in
                    Divider()
                    driveRow(drive)
                }
                if workspace.explorerSelection.count > 0 {
                    Text("Review or clear your selection in Space Explorer before scanning another drive.")
                        .font(.callout).foregroundStyle(.secondary)
                }
            } else {
                Text("Couldn’t read the list of mounted volumes. Check Finder and refresh.").foregroundStyle(.orange)
            }
        }.frame(maxWidth: .infinity, alignment: .leading).padding(16).panel()
    }

    private func driveRow(_ drive: ConnectedDrive) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(drive.name).font(.headline).lineLimit(1).truncationMode(.middle).help(drive.url.path)
                if drive.isReadOnly { Text("Read-only").foregroundStyle(.secondary) }
                Spacer()
                if drive.lowSpace { Label("Low space", systemImage: "exclamationmark.circle").foregroundStyle(.orange) }
                if let available = drive.available, let total = drive.total {
                    Text("\(bytes(available)) free of \(bytes(total))").monospacedDigit()
                } else {
                    Text("Capacity unavailable").foregroundStyle(.secondary)
                }
            }
            if let total = drive.total, let available = drive.available {
                ProgressView(value: Double(total - available), total: Double(total))
                    .tint(drive.lowSpace ? .orange : Color.ocean)
                    .accessibilityLabel("Used space on \(drive.name)")
            }
            HStack {
                Button("Space Explorer") { open(drive, trash: false) }
                    .disabled(!drive.identifiable || workspace.explorerSelection.count > 0)
                    .accessibilityLabel("Explore \(drive.name)")
                Button("Review Trash") { open(drive, trash: true) }
                    .disabled(!drive.identifiable || drive.isReadOnly)
                    .accessibilityLabel("Review Trash on \(drive.name)")
                Spacer()
                if !drive.canEject {
                    Text(drive.identifiable ? "Use Finder to eject" : "Drive identity unavailable")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Button { candidate = drive } label: { Label("Eject…", systemImage: "eject") }
                    .disabled(!drive.canEject).accessibilityLabel("Eject disk containing \(drive.name)")
            }.disabled(locked)
        }
    }

    private func open(_ drive: ConnectedDrive, trash: Bool) {
        guard !locked else { return }
        checking = true
        problem = nil
        Task {
            let current = await Task.detached(priority: .utility) { drive.isCurrent() }.value
            checking = false
            guard workspace.page == .monitor, workspace.monitorTab == .devices, !locked else { return }
            guard current else {
                problem = "This volume changed or disconnected. Check the refreshed list."
                monitor.refresh()
                return
            }
            if trash {
                workspace.trashDrive = drive
                workspace.page = .trash
            } else if workspace.explorerSelection.count == 0 {
                workspace.explore(drive.url)
            }
        }
    }

    private var accessories: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("Accessories", systemImage: "keyboard").font(.headline)
            if let items = monitor.accessories {
                if items.isEmpty { Text("No supported accessories detected.").foregroundStyle(.secondary) }
                ForEach(items) { item in
                    Divider()
                    HStack {
                        Text(item.name).lineLimit(1).truncationMode(.middle)
                        Text(item.transport).font(.callout).foregroundStyle(.secondary)
                        Spacer()
                        if let percent = item.percent {
                            let level = Int((Double(percent) / 25).rounded()) * 25
                            Label("\(percent)%", systemImage: "battery.\(level)percent")
                                .monospacedDigit().foregroundStyle(item.lowBattery ? Color.orange : Color.primary)
                        } else {
                            Text("Battery unavailable").foregroundStyle(.secondary)
                        }
                    }
                }
                Text("Shows USB and Bluetooth input accessories when macOS reports them. Some devices don’t share a battery level.")
                    .font(.callout).foregroundStyle(.secondary)
            } else {
                Text("Accessory readings unavailable. Try refreshing.").foregroundStyle(.orange)
            }
        }.frame(maxWidth: .infinity, alignment: .leading).padding(16).panel()
    }

    private var alerts: some View {
        @Bindable var monitor = metrics.devices
        return VStack(alignment: .leading, spacing: 12) {
            Label("Device notifications", systemImage: "bell").font(.headline)
            Toggle("Writable drive below 10% free and under 20 GB", isOn: $monitor.warnForSpace)
            Toggle("Accessory battery at 20% or less", isOn: $monitor.warnForBattery)
            if !metrics.health.notifications || metrics.health.paused {
                HStack {
                    Text("Enable or resume macOS notifications in Health to receive alerts.").foregroundStyle(.secondary)
                    Spacer()
                    Button("Health") { workspace.monitorTab = .health }
                }
            }
        }.toggleStyle(.switch).frame(maxWidth: .infinity, alignment: .leading).padding(16).panel()
    }
}
