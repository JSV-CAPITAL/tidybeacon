import CoveCore
import SwiftUI

struct HealthBadge: View {
    let health: HealthMonitor

    var body: some View {
        Label(health.summary, systemImage: health.alertCount > 0 ? "exclamationmark.triangle.fill" : "heart.text.square.fill")
            .font(.callout.weight(.medium)).foregroundStyle(health.alertCount > 0 ? Color.orange : .teal)
    }
}

struct FreeSpaceTarget: View {
    let metrics: Metrics

    var body: some View {
        Picker("Free space target", selection: Binding(get: { metrics.health.limitGB }, set: { value in
            metrics.health.limitGB = value
            metrics.refresh()
            if let sample = metrics.latest { metrics.health.check(sample, freeBytes: metrics.disk?.available) }
        })) {
            ForEach(HealthMonitor.limits, id: \.self) { Text("\($0) GB") }
        }.fixedSize()
    }
}

struct HealthView: View {
    let metrics: Metrics
    @Environment(Workspace.self) private var workspace
    let reviewApps: () -> Void
    private var health: HealthMonitor { metrics.health }
    @Environment(\.scenePhase) private var phase

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                HStack {
                    HealthBadge(health: health)
                    Spacer()
                    if let date = health.checked {
                        Text("Checked \(date.formatted(date: .omitted, time: .standard))")
                            .foregroundStyle(.secondary).monospacedDigit()
                    }
                }
                if let sample = metrics.latest {
                    VStack(spacing: 12) {
                        if let advice = health.processAdvice {
                            HStack {
                                Label(advice, systemImage: "cpu").foregroundStyle(.orange)
                                Spacer()
                                Button("Running Apps") {
                                    health.requestedIncident = health.incidents.active.first?.id
                                    reviewApps()
                                }
                            }
                            Divider()
                        }
                        if health.growth != nil || health.active[.storage] != nil {
                            HStack {
                                Label(health.growth ?? "Review storage usage", systemImage: "chart.line.uptrend.xyaxis")
                                    .foregroundStyle(.orange)
                                Spacer()
                                if let folder = metrics.trends.reviewFolder {
                                    Button(folder.reviewTitle) { folder.review(in: workspace, home: metrics.trends.home) }
                                        .accessibilityLabel("Review \(folder.name) in \(folder.reviewTitle)")
                                        .disabled(workspace.locked)
                                }
                                Button("Storage") { workspace.monitorTab = .storage }
                            }
                            Divider()
                        }
                        row(.storage, "internaldrive", "Free space", metrics.disk.map { bytes($0.available) } ?? "Unavailable",
                            "Warn below \(health.limitGB) GB. Clears at \(health.limitGB + 2) GB.",
                            "Review large files in Smart Scan. Check Trash before emptying it.")
                        Divider()
                        row(.cpu, "cpu", "CPU load", sample.cpuText,
                            "Warn after one minute at 90% or higher. Clears at 80%.",
                            "Check Running Apps for heavy workloads and pause tasks you don’t need.")
                        Divider()
                        row(.thermal, "thermometer.medium", "Thermal state", sample.state,
                            "Warn when macOS reports serious or critical heat.",
                            "Pause demanding tasks and make sure the Mac has airflow.")
                        Divider()
                        row(.memory, "memorychip", "Memory pressure", health.pressureText,
                            "Listens for macOS memory pressure warnings.",
                            "Save your work and close unused tabs or memory-intensive apps.")
                    }.padding(16).panel()
                    if sample.battery != nil { BatteryPanel() }
                }
                HStack {
                    FreeSpaceTarget(metrics: metrics)
                    Spacer()
                    if health.notifications {
                        Button(health.paused ? "Resume" : "Snooze 1 hr") { health.togglePause() }
                    }
                    Toggle("macOS notifications", isOn: Binding(get: { health.notifications }, set: health.setNotifications))
                        .toggleStyle(.switch).disabled(health.asking)
                }
                if let problem = health.problem {
                    Label(problem, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                } else if health.notifications && health.paused {
                    Text("Notifications paused until \(health.pausedUntil.formatted(date: .omitted, time: .shortened)).")
                }
                Text("Checks run locally while TidyBeacon is open, even with its window closed. Each issue sends at most one notification per hour and must clear before another can be sent.")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }.padding(1)
        }
        .task(id: phase) { if phase == .active { await health.verifyPermission() } }
    }

    private func row(_ issue: HealthSignal, _ icon: String, _ title: String, _ value: String,
                     _ rule: String, _ action: String) -> some View {
        let since = health.active[issue]
        return HStack(spacing: 14) {
            Image(systemName: icon).font(.title2).frame(width: 26)
                .foregroundStyle(since == nil ? Color.ocean : .orange)
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.headline)
                Text(since == nil ? rule : action).font(.callout).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer()
            VStack(alignment: .trailing, spacing: 4) {
                Text(value).monospacedDigit().fontWeight(.medium)
                if let since {
                    Text("Alert since \(since.formatted(date: .omitted, time: .shortened))")
                        .font(.caption).foregroundStyle(.orange)
                }
            }.fixedSize()
        }.accessibilityElement(children: .combine)
    }
}
