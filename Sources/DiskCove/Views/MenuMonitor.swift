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
        VStack(alignment: .leading, spacing: 12) {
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
                    Button { open(.storage) } label: {
                        meter("Storage", "\(bytes(disk.available)) free",
                              1 - Double(disk.available) / Double(disk.total), .teal)
                            .contentShape(Rectangle())
                    }.buttonStyle(.plain).help("Open storage history").disabled(workspace.locked)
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
                .buttonStyle(.plain).disabled(workspace.locked).help("View health monitoring")
            Divider()
            TopApps(locked: workspace.locked) { open(.apps) }
            Divider()
            HStack {
                Button("Open Monitor") { open(.system) }.buttonStyle(.borderedProminent)
                Spacer()
                Button("Quit") { NSApp.terminate(nil) }.disabled(workspace.moving)
            }
        }
        .padding(16).frame(width: 318).monospacedDigit()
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

private struct TopApps: View {
    let locked: Bool
    let showAll: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var metric = AppUsage.Metric.memory
    @State private var rows: [RunningApp]?
    @State private var hovering = false
    @State private var switchFailed = false
    @State private var anchor = NSView()

    private var leaders: [RunningApp] {
        let measured = (rows ?? []).filter { metric.value(for: $0.sample, cpu: $0.cpu) != nil }
        return Array(RunningApp.ranked(measured, by: metric).prefix(3))
    }

    var body: some View {
        let apps = leaders
        VStack(spacing: 6) {
            HStack {
                Text("Top apps").font(.headline)
                Spacer()
                Picker("Rank apps by", selection: $metric) {
                    ForEach(AppUsage.Metric.allCases, id: \.self) { Text($0.rawValue) }
                }.labelsHidden().pickerStyle(.segmented).controlSize(.small).fixedSize()
            }
            VStack(spacing: 0) {
                if rows == nil {
                    ProgressView("Sampling apps…").controlSize(.small)
                } else if apps.isEmpty {
                    Text(metric == .cpu && rows?.contains(where: { $0.sample != nil }) == true
                         ? "Waiting for CPU samples…" : "No app readings available")
                        .font(.callout).foregroundStyle(.secondary)
                } else {
                    ForEach(apps) { app in row(app) }
                }
            }
            .frame(maxWidth: .infinity, minHeight: 84)
            .contentShape(Rectangle())
            .onHover { hovering = $0 }
            HStack {
                let hint = metric == .cpu ? "100% = one core" : "Main processes only"
                Text(hovering && !apps.isEmpty ? "Paused while hovering" : hint)
                    .font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("Running Apps", action: showAll).buttonStyle(.link).disabled(locked)
            }
            if switchFailed {
                Text("Couldn’t switch apps. Try again in Running Apps.").font(.caption).foregroundStyle(.orange)
            }
        }
        .background(MenuAnchor(view: anchor))
        .task {
            while !Task.isCancelled {
                if anchor.window?.isVisible == true {
                    if !hovering || leaders.isEmpty { rows = RunningApp.snapshot(previous: rows ?? []) }
                } else if rows != nil {
                    rows = nil
                    hovering = false
                    switchFailed = false
                }
                try? await Task.sleep(for: .seconds(rows == nil ? 1 : 2))
            }
        }
        .onDisappear { rows = nil; hovering = false; switchFailed = false }
    }

    private func row(_ app: RunningApp) -> some View {
        let value = app.reading(metric)
        let selfApp = app.id == NSRunningApplication.current
        return Button {
            guard let current = app.current, current.activate(options: []) else {
                switchFailed = true
                return
            }
            switchFailed = false
            dismiss()
        } label: {
            HStack(spacing: 8) {
                if let icon = app.id.icon {
                    Image(nsImage: icon).resizable().frame(width: 20, height: 20)
                }
                Text(app.name).lineLimit(1).truncationMode(.middle)
                Spacer()
                Text(value).fontWeight(.medium).fixedSize()
            }.frame(height: 28).contentShape(Rectangle())
        }
        .buttonStyle(.plain).disabled(selfApp || locked)
        .accessibilityLabel("\(app.name), \(metric.rawValue) \(value)")
        .accessibilityHint("Switch to this app")
        .help(selfApp ? app.name : "Switch to \(app.name)")
    }
}

// The menu panel can retain its SwiftUI content while hidden.
private struct MenuAnchor: NSViewRepresentable {
    let view: NSView
    func makeNSView(context: Context) -> NSView { view }
    func updateNSView(_ nsView: NSView, context: Context) {}
}
