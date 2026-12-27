import SwiftUI
import CoveCore

struct AppAlertMenu: View {
    let health: HealthMonitor
    let app: ProcessLoad

    var body: some View {
        if let key = app.alertKey {
            let until = health.appAlerts.silenced[key] ?? .distantPast
            let silenced = until > (health.checked ?? .now)
            Menu {
                if silenced {
                    Button("Resume notifications") { health.setAppSilence(key, until: nil) }
                }
                Button("Snooze for 1 hour") { health.setAppSilence(key, until: .now + 3600) }
                Button("Mute this app") { health.setAppSilence(key, until: .distantFuture) }
            } label: {
                Label(silenced ? (until == .distantFuture ? "Muted" : "Snoozed") : "App alerts",
                      systemImage: silenced ? "bell.slash" : "bell")
            }
            .fixedSize().help("Notification preferences for \(key)")
        } else {
            Text("No app ID for notifications").font(.caption).foregroundStyle(.secondary)
        }
    }
}

struct IncidentReview: View {
    @Bindable var health: HealthMonitor
    let focus: UUID?
    let inspect: (ProcessLoad) -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("Performance incidents").font(.title2.bold())
                Spacer()
                Button("Clear ended") { health.clearIncidents() }.disabled(health.incidents.recent.isEmpty)
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if let focus {
                        if let incident = health.incidents.incident(focus) {
                            card(incident)
                        } else {
                            Text("This notification’s readings are no longer available.").foregroundStyle(.secondary)
                        }
                    }
                    settings
                    if health.incidents.active.isEmpty && health.incidents.recent.isEmpty {
                        ContentUnavailableView("No incidents this session", systemImage: "waveform.path.ecg",
                            description: Text("Sustained CPU use, high memory use during pressure and repeated response timeouts appear here."))
                    } else {
                        ForEach(health.incidents.active + health.incidents.recent) { issue in
                            if issue.id != focus { card(issue) }
                        }
                    }
                }.padding(1)
            }
            Text("Active incidents and the last 40 ended incidents stay in memory until you quit. High use can be normal during a build or export.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }.padding(22).frame(width: 640, height: 560)
    }

    private var settings: some View {
        VStack(alignment: .leading, spacing: 9) {
            Toggle("Automatically check app responsiveness", isOn: $health.automaticResponses)
                .toggleStyle(.switch)
            if health.automaticResponses && !health.responsePermission {
                HStack {
                    Label("Checks paused. Accessibility access is required.", systemImage: "lock")
                    Spacer()
                    Link("Open Settings", destination: URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!)
                }.foregroundStyle(.orange)
            }
            Text("Checks one app at a time using its Accessibility role. Two timeouts can mean a busy or unresponsive app. No app is closed automatically.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Divider()
            Toggle("macOS notifications", isOn: Binding(get: { health.notifications }, set: health.setNotifications))
                .toggleStyle(.switch).disabled(health.asking)
            if let problem = health.problem { Text(problem).foregroundStyle(.orange) }
            Text("Shared with Health. Open an app’s history to snooze or mute its notifications.")
                .font(.callout).foregroundStyle(.secondary)
            let now = health.checked ?? .now
            ForEach(health.appAlerts.silenced.keys.sorted(), id: \.self) { key in
                if let until = health.appAlerts.silenced[key], until > now {
                    HStack {
                        Text(key).lineLimit(1).truncationMode(.middle).help(key)
                        Spacer()
                        Text(until == .distantFuture ? "Muted" : "Until \(until.formatted(date: .omitted, time: .shortened))")
                            .foregroundStyle(.secondary)
                        Button("Resume") { health.setAppSilence(key, until: nil) }
                            .accessibilityLabel("Resume alerts for \(key)")
                    }
                }
            }
        }.padding(14).panel()
    }

    private func card(_ issue: PerformanceIncidents.Incident) -> some View {
        let app = health.incidents.liveApp(for: issue.id, in: health.processes)
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(issue.name).font(.headline).lineLimit(1)
                Spacer()
                if let app {
                    AppAlertMenu(health: health, app: app)
                    Button("Inspect") { inspect(app) }.accessibilityLabel("Inspect \(app.name)")
                }
            }
            Text(issue.reason.rawValue).foregroundStyle(issue.ended == nil ? Color.orange : Color.primary)
            reading("At alert", issue.before)
            if let after = issue.after {
                reading("At end", after)
            } else if let end = issue.ended {
                Text("Readings ended at \(end.formatted(date: .omitted, time: .standard)). No matching follow-up sample.")
                    .font(.callout).foregroundStyle(.secondary)
            } else if let latest = app?.history.last {
                reading("Latest", latest)
            }
            if let result = issue.comparison {
                Text(result).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }.padding(14).panel()
    }

    private func reading(_ label: String, _ sample: ProcessLoad.Reading) -> some View {
        HStack {
            Text(label).frame(width: 62, alignment: .leading)
            Text(sample.date, style: .time)
            Spacer()
            Text("CPU " + (sample.cpu?.formatted(.percent.precision(.fractionLength(1))) ?? "—"))
            Text(sample.residentBytes?.formatted(.byteCount(style: .memory)) ?? "—")
                .frame(width: 96, alignment: .trailing).help("Resident memory")
            Text(NetworkUsage.rate(sample.writesPerSecond)).frame(width: 100, alignment: .trailing).help("Disk writes")
        }.font(.callout).monospacedDigit().foregroundStyle(.secondary)
    }
}
