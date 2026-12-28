import CoveCore
import SwiftUI

private extension PerformanceHistory.Signal {
    var title: String {
        switch self {
        case .cpu: "Sustained CPU use"
        case .memory: "High memory use during pressure"
        case .timeout: "Repeated response timeouts"
        case .writes: "Repeated disk writes"
        case .workers: "Background group activity"
        }
    }

    var advice: String {
        switch self {
        case .cpu: "Check for builds or exports. Review busy helpers in Running Apps."
        case .memory: "Save work, close unused tabs or documents and check memory pressure again."
        case .timeout: "Allow busy tasks to finish. If timeouts continue, check for app updates."
        case .writes: "Check sync and backup tasks. Compare actual free space in Storage History."
        case .workers: "Check Background Groups in Running Apps for builds or tests launched by this app."
        }
    }
}

private extension PerformanceHistory.Summary {
    func observed(_ version: String? = nil) -> String {
        let count = days(version: version)
        return count == 1 ? "1 observed day" : "\(count) observed days"
    }
}

struct PerformanceHistoryButton: View {
    let health: HealthMonitor
    var smartCare = false
    @State private var showing = false

    var body: some View {
        HStack(spacing: 14) {
            if smartCare {
                Image(systemName: "calendar").font(.title2).foregroundStyle(Color.ocean)
                VStack(alignment: .leading, spacing: 4) {
                    if let app = health.patterns.first {
                        let signal = app.mostFrequent
                        Text("\(app.name) · \(signal.title)").font(.headline)
                        Text("\(app.days(signal)) of \(app.observed()). \(signal.advice)")
                            .font(.callout).foregroundStyle(.secondary)
                    } else {
                        Text("Seven-day performance history").font(.headline)
                        Text(health.diagnostics.enabled ? "No warnings recorded yet." : "Optional local summaries can reveal recurring slowdowns.")
                            .font(.callout).foregroundStyle(.secondary)
                    }
                }
                Spacer()
            }
            Button("7-Day History") { showing = true }
                .accessibilityLabel("Review seven-day performance history and settings")
                .sheet(isPresented: $showing) { PerformanceHistoryView(health: health) }
        }
    }
}

private struct PerformanceHistoryView: View {
    let health: HealthMonitor
    @Environment(\.dismiss) private var dismiss
    @State private var confirming = false
    @State private var turnOff = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Seven-day performance history").font(.title2.bold())
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
            }
            HStack {
                Toggle("Keep daily summaries on this Mac", isOn: Binding(get: { health.diagnostics.enabled }, set: { enabled in
                    if enabled { health.resetHistory(enabled: true) }
                    else { turnOff = true; confirming = true }
                })).toggleStyle(.switch).disabled(health.diagnostics.unreadable)
                Spacer()
                Button("Clear History…") { turnOff = false; confirming = true }
                    .disabled(health.diagnostics.isEmpty && !health.diagnostics.unreadable)
            }
            Text("Stores app names, bundle IDs, versions, observed days and warning types in local preferences. Older days expire while TidyBeacon runs or on reopening. Turning this off clears the summaries.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if let problem = health.historyProblem {
                Label(problem, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
            }
            if health.diagnostics.full {
                Text("History is full. New app days are skipped until older days expire.").foregroundStyle(.orange)
            }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 12) {
                    if health.diagnostics.enabled && health.patterns.isEmpty {
                        Label("No warnings recorded. Short samples and gaps can miss activity.", systemImage: "clock")
                    }
                    ForEach(health.patterns) { app in card(app) }
                    VStack(alignment: .leading, spacing: 6) {
                        Text("How days count").font(.headline)
                        Text("Identified apps in Applications count after a minute of sampling or a repeated timeout. Each signal counts once per day. Timeouts need separate automatic response checks in Incidents.")
                        Text("CPU requires 80% of a core for a minute. Memory requires 1 GiB for a minute and a pressure warning. Writes require three high-rate intervals at 10 MiB/s or more spanning ten seconds within a minute.")
                        Text("After a minute, high load, rapid growth or sustained counts in a background group can flag its direct parent app. Worker names, paths and process IDs aren’t saved.")
                        Text("Gaps and missing counters limit coverage. Writes include overwrites. App versions can overlap and workloads change. These observations cannot establish the cause of a slowdown.")
                    }.font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }.padding(1)
            }
        }.padding(22).frame(width: 640, height: 560)
        .alert(turnOff ? "Turn off and clear history?" : "Clear seven-day history?", isPresented: $confirming) {
            Button("Cancel", role: .cancel) {}
            Button(turnOff ? "Turn Off and Clear" : "Clear History", role: .destructive) {
                health.resetHistory(enabled: !turnOff && health.diagnostics.enabled)
            }
        } message: {
            Text("Only saved performance summaries will be removed. Live incidents, alerts and other histories stay in place.")
        }
    }

    private func card(_ app: PerformanceHistory.Summary) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            Text(app.name).font(.headline)
            Text(app.id).font(.caption).foregroundStyle(.secondary)
            ForEach(PerformanceHistory.Signal.allCases, id: \.self) { signal in
                if app.days(signal) > 0 {
                    Text("\(signal.title) · \(app.days(signal)) of \(app.observed())")
                    Text(signal.advice).font(.callout).foregroundStyle(.secondary)
                }
            }
            Divider()
            ForEach(app.versions, id: \.self) { version in
                let counts = PerformanceHistory.Signal.allCases.compactMap { signal -> String? in
                    let n = app.days(signal, version: version)
                    return n > 0 ? "\(signal.title) \(n)" : nil
                }
                let detail = counts.isEmpty ? "No warnings recorded" : counts.joined(separator: " · ")
                Text("v\(version) · \(app.observed(version)) · \(detail)")
                    .font(.callout).foregroundStyle(.secondary)
            }
        }.frame(maxWidth: .infinity, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true).padding(14).panel(12)
    }
}
