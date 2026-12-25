import SwiftUI
import CoveCore

struct MenuReading: View {
    let metrics: Metrics

    var body: some View {
        let cpu = metrics.latest?.cpuText ?? "—"
        HStack(spacing: 4) {
            Image(systemName: metrics.health.alertCount > 0 ? "exclamationmark.triangle.fill" : "waveform.path.ecg")
            Text(cpu).monospacedDigit()
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("DiskCove CPU load \(cpu). \(metrics.health.summary)")
        .onAppear { metrics.start() }
    }
}

struct MenuMonitor: View {
    let workspace: Workspace
    let metrics: Metrics
    @Environment(\.openWindow) private var openWindow
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 15) {
            HStack {
                Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 30, height: 30)
                Text("DiskCove").font(.system(size: 17, weight: .bold, design: .rounded))
                Spacer()
                if let sample = metrics.latest, let value = sample.battery {
                    Label(value.formatted(.percent.precision(.fractionLength(0))), systemImage: sample.batteryIcon)
                        .foregroundStyle(.secondary)
                }
            }
            if let s = metrics.latest {
                meter("CPU load", s.cpuText, s.cpu, .ocean)
                meter("Memory in use", s.memoryText, s.memory, .purple)
                if let disk = metrics.disk {
                    meter("Storage", "\(bytes(disk.available)) free",
                          1 - Double(disk.available) / Double(disk.total), .teal)
                } else { Text("Storage unavailable").foregroundStyle(.secondary) }
                reading("Thermal state", s.state)
                Button { open(.network) } label: {
                    HStack {
                        if s.network.state == .active {
                            Label(NetworkUsage.rate(s.network.download), systemImage: "arrow.down.circle.fill")
                                .foregroundStyle(Color.ocean)
                            Spacer()
                            Label(NetworkUsage.rate(s.network.upload), systemImage: "arrow.up.circle.fill")
                                .foregroundStyle(Color.teal)
                        } else {
                            Label(s.network.status, systemImage: "network")
                        }
                        Spacer()
                        Image(systemName: "chevron.right").font(.caption).foregroundStyle(.secondary)
                    }.lineLimit(1).minimumScaleFactor(0.85).contentShape(Rectangle())
                }.buttonStyle(.plain).disabled(workspace.locked).help("Open network activity")
                    .accessibilityLabel(s.network.state == .active
                        ? "Network. Download \(NetworkUsage.rate(s.network.download)), upload \(NetworkUsage.rate(s.network.upload))"
                        : "Network. \(s.network.status)")
            } else { ProgressView("Sampling…") }
            Button { open(.health) } label: { HealthBadge(health: metrics.health) }
                .buttonStyle(.plain).help("View health monitoring")
            Divider()
            HStack {
                Button("Open Monitor") { open(.system) }.buttonStyle(.borderedProminent)
                Spacer()
                Button("Quit") { NSApp.terminate(nil) }.disabled(workspace.moving)
            }
        }
        .padding(18).frame(width: 292).monospacedDigit()
        .onAppear { metrics.start(); metrics.refresh() }
    }

    private func open(_ tab: MonitorTab) {
        if !workspace.locked { workspace.monitorTab = tab; workspace.page = .monitor }
        dismiss()
        openWindow(id: "main", value: "dashboard")
        NSApp.activate()
    }

    private func reading(_ title: String, _ text: String) -> some View {
        HStack {
            Text(title).foregroundStyle(.secondary)
            Spacer()
            Text(text).fontWeight(.medium)
        }
        .accessibilityElement(children: .combine)
    }

    private func meter(_ title: String, _ text: String, _ value: Double?, _ tint: Color) -> some View {
        VStack(spacing: 7) {
            reading(title, text)
            GeometryReader { size in
                Capsule().fill(tint.opacity(0.15)).overlay(alignment: .leading) {
                    Capsule().fill(tint).frame(width: size.size.width * min(1, max(0, value ?? 0)))
                }
            }.frame(height: 6).accessibilityHidden(true)
        }
    }
}
