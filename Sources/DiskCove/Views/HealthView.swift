import CoveCore
import SwiftUI

extension MacHealth.Signal {
    var destination: Page {
        switch self {
        case .malware, .protection: .malware
        case .integrity: .integrity
        case .updates: .updates
        default: .monitor
        }
    }

    @MainActor func review(workspace: Workspace, metrics: Metrics) {
        guard !workspace.locked else { return }
        switch self {
        case .storage, .growth: workspace.monitorTab = .storage
        case .drive: workspace.monitorTab = .diagnostics
        case .battery: workspace.monitorTab = .system
        case .processes, .cpu, .memory, .thermal:
            metrics.health.requestedIncident = self == .processes ? metrics.health.incidents.active.first?.id : nil
            workspace.monitorTab = .apps
        default: break
        }
        workspace.showResults(destination)
    }
}

struct HealthBadge: View {
    let assessment: MacHealth

    var body: some View {
        let warning = assessment.actions.first
        Label(assessment.headline, systemImage: warning == nil ? "heart.text.square.fill" : "exclamationmark.triangle.fill")
            .font(.callout.weight(.medium))
            .foregroundStyle(warning == nil ? Color.ocean : warning?.state == .urgent ? Color.red : Color.orange)
    }
}

struct CareHealth: View {
    let workspace: Workspace
    let metrics: Metrics

    var body: some View {
        let assessment = metrics.assessment(for: workspace)
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 5) {
                HStack {
                    Text("Mac Health").font(.headline)
                    HealthBadge(assessment: assessment)
                }
                Text(assessment.actions.first?.evidence ?? assessment.coverage)
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                if let change = assessment.improvements.first {
                    Text("Observed · \(change.id.rawValue) · \(change.before) → \(change.after)").font(.callout)
                }
            }
            Spacer()
            if let first = assessment.actions.first {
                Button(first.action) { first.id.review(workspace: workspace, metrics: metrics) }
            }
            Button("All readings") {
                workspace.monitorTab = .health
                workspace.page = .monitor
            }
        }.disabled(workspace.locked).padding(14).panel(12)
    }
}

struct FreeSpaceTarget: View {
    let metrics: Metrics

    var body: some View {
        Picker("Free space target", selection: Binding(get: { metrics.health.reserve }, set: { value in
            metrics.health.reserve = value
            metrics.refresh()
            if let sample = metrics.latest {
                metrics.health.check(sample, freeBytes: metrics.disk?.available,
                                     diskUpdated: metrics.updated, volume: metrics.disk?.volume, rapid: metrics.trends.rapid)
            }
        })) {
            ForEach([false, true], id: \.self) { binary in
                Section(binary ? "Binary" : "Decimal") {
                    ForEach(StorageReserve.choices, id: \.self) { amount in
                        let value = StorageReserve(amount, binary: binary)
                        Text(value.label).tag(value)
                    }
                }
            }
        }.fixedSize()
    }
}

struct HealthView: View {
    let metrics: Metrics
    @Environment(Workspace.self) private var workspace
    private var health: HealthMonitor { metrics.health }
    @Environment(\.scenePhase) private var phase

    var body: some View {
        let assessment = metrics.assessment(for: workspace)
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("Mac Health").font(.title2.bold())
                        HealthBadge(assessment: assessment)
                        Spacer()
                        Button("Alert Inbox") { workspace.monitorTab = .inbox }
                    }
                    Text(assessment.coverage).font(.callout).foregroundStyle(.secondary)
                }
                if !assessment.actions.isEmpty {
                    Text("Review first").font(.headline)
                    ForEach(assessment.actions) { item in reading(item) }
                }
                if !assessment.improvements.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        Label("Observed improvements", systemImage: "chart.line.uptrend.xyaxis").font(.headline)
                        ForEach(assessment.improvements) { change in
                            Text("\(change.id.rawValue) · \(change.before) → \(change.after) · \(change.date.formatted(date: .omitted, time: .shortened))")
                                .monospacedDigit()
                        }
                        Text("These alerts cleared in the last 15 minutes. Other activity can affect readings, so the cause is unknown.")
                            .font(.callout).foregroundStyle(.secondary)
                    }.frame(maxWidth: .infinity, alignment: .leading).padding(14).panel(12)
                }
                Text("Other readings").font(.headline)
                Text("Live readings expire after 10–45 seconds. Device and scan results expire after 24 hours. Off and unchecked options don’t count as warnings.")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                ForEach(assessment.items.filter { !$0.needsReview }) { item in reading(item) }
                if metrics.latest?.battery != nil { BatteryPanel(monitor: health) }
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
                Text("Health checks run locally while TidyBeacon is open. Health warnings are limited to one per episode and hour. Configure alerts after quitting separately in Alert Inbox.")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }.padding(1)
        }
        .task(id: phase) { if phase == .active { await health.verifyPermission() } }
    }

    private func reading(_ item: MacHealth.Item) -> some View {
        HStack(spacing: 14) {
            VStack(alignment: .leading, spacing: 5) {
                HStack {
                    Text(item.id.rawValue).font(.headline)
                    Text(item.state.rawValue).font(.callout.weight(.medium))
                        .foregroundStyle(item.needsReview ? Color.orange : Color.secondary)
                    if let date = item.observed {
                        Text(date.formatted(date: .abbreviated, time: .standard)).font(.caption).foregroundStyle(.secondary)
                    }
                }
                Text(item.evidence).monospacedDigit()
                Text(item.guidance).font(.callout).foregroundStyle(.secondary)
            }.fixedSize(horizontal: false, vertical: true).accessibilityElement(children: .combine)
            Spacer()
            Button(item.action) { item.id.review(workspace: workspace, metrics: metrics) }
                .disabled(workspace.locked)
                .accessibilityLabel("\(item.action) for \(item.id.rawValue)")
        }.padding(14).panel(12)
    }
}
