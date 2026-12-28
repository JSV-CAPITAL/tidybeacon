import SwiftUI
import CoveCore

struct MenuReading: View {
    let metrics: Metrics
    let workspace: Workspace

    var body: some View {
        let assessment = metrics.assessment(for: workspace)
        let cpu = metrics.latest?.cpuText ?? "—"
        HStack(spacing: 4) {
            Image(systemName: !assessment.actions.isEmpty ? "exclamationmark.triangle.fill" : "waveform.path.ecg")
            Text(cpu).monospacedDigit()
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("TidyBeacon CPU load \(cpu). \(assessment.headline). \(workspace.protectionStatus)")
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
                Text("TidyBeacon").font(.system(size: 17, weight: .bold, design: .rounded))
                Spacer()
                if let sample = metrics.latest, let value = sample.battery {
                    Label(value.formatted(.percent.precision(.fractionLength(0))), systemImage: sample.batteryIcon)
                        .foregroundStyle(.secondary)
                }
            }
            if let s = metrics.latest {
                Button { open(.system) } label: {
                    HStack(spacing: 18) {
                        compactGraph("CPU load", s.cpuText, \.cpu, .ocean)
                        compactGraph("Memory", s.memoryText, \.memory, .tide)
                    }.padding(12).panel(12).contentShape(Rectangle())
                }.buttonStyle(.plain).disabled(workspace.locked).help("View recent CPU and memory activity")
                Button { open(.system) } label: {
                    reading("Swap · pressure", "\(s.swapText) · \(metrics.health.pressureText)")
                        .contentShape(Rectangle())
                }.buttonStyle(.plain).disabled(workspace.locked).help("View memory and swap history")
                if let disk = metrics.disk {
                    Button { open(.storage) } label: {
                        meter("Storage", "\(bytes(disk.available)) free",
                              1 - Double(disk.available) / Double(disk.total), .ocean)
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
            let assessment = metrics.assessment(for: workspace)
            Button { open(.health) } label: {
                HStack {
                    HealthBadge(assessment: assessment)
                    Spacer()
                    Image(systemName: "chevron.right").font(.caption)
                }.contentShape(Rectangle())
            }.buttonStyle(.plain).disabled(workspace.locked).help("View all Mac Health readings")
            if let first = assessment.actions.first {
                Button {
                    first.id.review(workspace: workspace, metrics: metrics)
                    dismiss()
                    openWindow(id: "main", value: "dashboard")
                    NSApp.activate()
                } label: {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(first.evidence).font(.callout).foregroundStyle(.secondary).lineLimit(2)
                        Text(first.action).foregroundStyle(Color.ocean)
                    }.frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                }.buttonStyle(.plain).disabled(workspace.locked)
            } else if let change = assessment.improvements.first {
                Text("Observed · \(change.id.rawValue) · \(change.before) → \(change.after)").font(.callout)
            }
            Button { open(nil) } label: {
                VStack(alignment: .leading, spacing: 2) {
                    Label(workspace.protectionStatus, systemImage: workspace.protectionWarning ? "exclamationmark.shield" : "shield")
                        .lineLimit(2)
                    if let coverage = workspace.maintenance.menuCoverage {
                        Text(coverage).font(.callout).foregroundStyle(.secondary)
                    }
                }.accessibilityElement(children: .combine)
            }.buttonStyle(.plain).disabled(workspace.locked).help("Review helper alerts and monitoring coverage")
            if let inbox = metrics.health.inbox {
                Button { open(.inbox) } label: {
                    Label("Alert Inbox · \(inbox.entries.filter { $0.pending(at: .now) }.count) pending", systemImage: "bell")
                }.buttonStyle(.plain).disabled(workspace.locked)
            }
            DeviceSummary(monitor: metrics.devices, locked: workspace.locked) { open(.devices) }
            TopApps(health: metrics.health, locked: workspace.locked) { open(.apps) }
            Divider()
            HStack {
                Button("Smart Care") {
                    guard !workspace.locked else { return }
                    workspace.showingSummary = false
                    workspace.page = .overview
                    dismiss()
                    openWindow(id: "main", value: "dashboard")
                    NSApp.activate()
                }.buttonStyle(BeaconButton()).disabled(workspace.locked)
                Button("Open Monitor") { open(.system) }.disabled(workspace.locked)
                Spacer()
                Button("Quit") { NSApp.terminate(nil) }.disabled(workspace.moving)
            }
        }
        .padding(17).frame(width: 346).monospacedDigit().background(Color.canvas).tint(.action)
        .onAppear { metrics.start(); metrics.refresh() }
    }

    private func open(_ tab: MonitorTab?) {
        guard !workspace.locked else { return }
        if let tab { workspace.monitorTab = tab; workspace.page = .monitor }
        else { workspace.page = .malware }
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

    private func compactGraph(_ name: String, _ value: String, _ key: KeyPath<MacSample, Double?>, _ color: Color) -> some View {
        VStack(spacing: 8) {
            reading(name, value)
            let samples = metrics.samples.suffix(30).compactMap { $0[keyPath: key] }
            if samples.count > 1 {
                Trace(values: samples, color: color, fraction: true).frame(height: 32)
            } else {
                ProgressView(value: min(1, max(0, samples.last ?? 0))).tint(color).frame(height: 32)
            }
        }.frame(maxWidth: .infinity)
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
    let health: HealthMonitor
    let locked: Bool
    let showAll: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var metric = AppUsage.Metric.memory
    @State private var paused: [ProcessLoad]?
    @State private var switchFailed = false
    private var rows: [ProcessLoad]? { paused ?? health.processes?.apps }
    private var leaders: [ProcessLoad] {
        let measured = (rows ?? []).filter { $0.reading(metric) != nil }
        return Array(ProcessLoad.ranked(measured, by: metric).prefix(3))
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
                    Text(metric == .cpu && rows?.isEmpty == false
                         ? "Waiting for CPU samples…" : "No app readings available")
                        .font(.callout).foregroundStyle(.secondary)
                } else {
                    ForEach(apps) { app in row(app) }
                }
            }
            .frame(maxWidth: .infinity, minHeight: 84)
            .contentShape(Rectangle())
            .onHover { paused = $0 && !apps.isEmpty ? health.processes?.apps : nil }
            HStack {
                let hint = metric == .cpu ? "100% = one core" : metric == .writes ? "Observed across all disks" : "Includes matched helpers"
                Text(paused != nil ? "Paused while hovering" : hint)
                    .font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("Running Apps", action: showAll).buttonStyle(.link).disabled(locked)
            }
            if switchFailed {
                Text("Couldn’t switch apps. Try again in Running Apps.").font(.caption).foregroundStyle(.orange)
            }
        }
        .onDisappear { paused = nil; switchFailed = false }
    }

    private func row(_ app: ProcessLoad) -> some View {
        let value = app.formatted(metric)
        let selfApp = app.id == getpid()
        return Button {
            guard let current = app.current, current.activate(options: []) else {
                switchFailed = true
                return
            }
            switchFailed = false
            dismiss()
        } label: {
            HStack(spacing: 8) {
                if let icon = app.current?.icon {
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
