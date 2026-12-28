import SwiftUI
import ServiceManagement
import CoveCore

@MainActor
extension ProcessLoad {
    static func ranked(_ rows: [Self], by metric: AppUsage.Metric) -> [Self] {
        rows.sorted {
            let a = $0.reading(metric) ?? -1
            let b = $1.reading(metric) ?? -1
            return a == b ? $0.name.localizedStandardCompare($1.name) == .orderedAscending : a > b
        }
    }

    func formatted(_ metric: AppUsage.Metric) -> String {
        switch metric {
        case .writes: NetworkUsage.rate(writesPerSecond)
        case .memory: residentBytes?.formatted(.byteCount(style: .memory)) ?? "—"
        case .cpu: cpu?.formatted(.percent.precision(.fractionLength(1))) ?? "—"
        }
    }

    var current: NSRunningApplication? {
        guard let app = NSRunningApplication(processIdentifier: id),
              app.activationPolicy == .regular, !app.isTerminated,
              let fresh = AppUsage.read(pid: id), main.sameProcess(as: fresh) else { return nil }
        return app
    }

    var alertKey: String? {
        guard let identifier = current?.bundleIdentifier, !identifier.isEmpty else { return nil }
        return identifier.lowercased()
    }

    func canQuit(_ app: NSRunningApplication) -> Bool {
        app != NSRunningApplication.current && AppUsage.allowsQuit(bundleID: app.bundleIdentifier, location: app.bundleURL)
    }

    func requestQuit(health: HealthMonitor) -> Bool {
        guard let app = current, canQuit(app) else { return false }
        guard app.terminate() else { return false }
        health.trackQuit(app, name: name, instance: main.instance)
        return true
    }
}

struct AppUsageView: View {
    let health: HealthMonitor
    @State private var background = false
    @State private var persistent = false
    @State private var writer: ProcessLoad?
    private enum Detail: Identifiable {
        case app(ProcessLoad)
        case workers
        case incidents(UUID?)
        var id: String {
            switch self {
            case .app(let app): app.main.instance
            case .workers: "workers"
            case .incidents(let id): id?.uuidString ?? "incidents"
            }
        }
    }
    @State private var selected: Detail?
    @State private var query = ""
    @State private var checking: pid_t?
    @State private var result: String?
    private var rows: [ProcessLoad] {
        guard let report = health.processes else { return [] }
        let all = background ? report.background : report.apps
        return all.filter { row in
            if let writer { return row.main.sameProcess(as: writer.main) }
            guard !persistent || row.sustained || row.sustainedMemory else { return false }
            return query.isEmpty || row.name.localizedCaseInsensitiveContains(query) || String(row.id).contains(query)
                || row.helpers.contains { $0.name.localizedCaseInsensitiveContains(query) || String($0.id).contains(query) }
        }
    }
    @State private var metric = AppUsage.Metric.memory
    @State private var candidate: ProcessLoad?
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Picker("Processes", selection: Binding(get: { background }, set: {
                    background = $0
                    writer = nil
                    query = ""
                    result = nil
                    error = nil
                })) {
                    Text("Apps").tag(false)
                    Text("Background").tag(true)
                }.labelsHidden().pickerStyle(.segmented).fixedSize()
                if let writer {
                    Button { self.writer = nil } label: {
                        Label(writer.name, systemImage: "xmark.circle.fill").lineLimit(1)
                    }.help("Show all processes").accessibilityLabel("Clear disk writer filter")
                } else {
                    TextField("Name or PID", text: $query).textFieldStyle(.roundedBorder)
                }
                Spacer()
                Picker("Sort by", selection: $metric) {
                    ForEach(AppUsage.Metric.allCases, id: \.self) { Text($0.rawValue) }
                }.pickerStyle(.segmented).fixedSize()
                Button { error = nil; result = nil; health.refreshProcesses() } label: { Image(systemName: "arrow.clockwise") }
                    .accessibilityLabel("Refresh running apps").help("Refresh running apps")
            }
            HStack {
                Toggle("Sustained load", isOn: $persistent).toggleStyle(.checkbox).disabled(writer != nil)
                Text(persistent ? "At least 80% of a CPU core or 1 GiB of resident memory for a minute. High usage can be normal."
                     : background ? "Other processes in your account. Matched helpers appear under their apps."
                     : "Choose an app for its history and helpers. 100% CPU equals one core. Resident memory can include shared pages.")
                    .foregroundStyle(.secondary).font(.callout).fixedSize(horizontal: false, vertical: true)
                Spacer()
                Button("Background Groups (\(health.processes?.workers.count ?? 0))") { selected = .workers }
                    .fixedSize().help("Review related processes without controlling them")
            }
            HStack {
                if let issue = health.incidents.active.first, let advice = health.processAdvice {
                    Button { inspect(issue.id) } label: {
                        Label(advice, systemImage: "waveform.path.ecg").foregroundStyle(.orange).lineLimit(1)
                    }.buttonStyle(.link).help("Inspect \(issue.name)")
                } else {
                    Text("Review performance alerts and automatic response checks.")
                        .font(.callout).foregroundStyle(.secondary)
                }
                Spacer()
                PerformanceHistoryButton(health: health)
                Button { selected = .incidents(nil) } label: {
                    Label("Incidents (\(health.incidents.active.count + health.incidents.recent.count))", systemImage: "clock.arrow.circlepath")
                }
            }
            if metric == .writes {
                Text("Observed writes across all disks can include overwrites. " +
                     (health.processes?.writesIncomplete == true ? "Some counters are unavailable." : "Rates need two readings."))
                    .font(.callout).foregroundStyle(.secondary)
            }
            if health.processes == nil {
                ProgressView("Measuring processes…")
            } else if rows.isEmpty {
                ContentUnavailableView(writer != nil ? "Writer closed or unavailable" : query.isEmpty && !persistent ? "No readable processes found" : "No matching processes", systemImage: "macwindow")
            } else {
                VStack(spacing: 0) {
                    HStack(spacing: 14) {
                        Text(background ? "Process" : "Application").frame(maxWidth: .infinity, alignment: .leading)
                        Text("CPU").frame(width: 78, alignment: .trailing)
                        Text(metric == .writes ? "Disk writes" : "Resident memory").frame(width: 123, alignment: .trailing)
                        if !background { Text("Actions").frame(width: 176) }
                    }.font(.callout.weight(.medium)).foregroundStyle(.secondary)
                        .padding(.horizontal, 16).frame(height: 36)
                    Divider()
                    ScrollView {
                        LazyVStack(spacing: 0) {
                            ForEach(ProcessLoad.ranked(rows, by: metric)) { app in
                                row(app)
                                Divider().padding(.leading, 56)
                            }
                        }
                    }
                }.panel()
            }
            if let result {
                Label(result, systemImage: "waveform.path.ecg").fixedSize(horizontal: false, vertical: true)
            }
            if let result = health.quitResult {
                HStack {
                    Label(result, systemImage: "chart.line.uptrend.xyaxis").fixedSize(horizontal: false, vertical: true)
                    Spacer()
                    Button { health.dismissQuitResult() } label: { Image(systemName: "xmark") }
                        .accessibilityLabel("Dismiss resource comparison")
                }.font(.callout).padding(10).panel()
            }
            if let error {
                Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
            }
            HStack {
                Button("Login Items…") { SMAppService.openSystemSettingsLoginItems() }
                    .help("Manage login items and background activity in System Settings")
                Button("Activity Monitor") {
                    let monitor = URL(fileURLWithPath: "/System/Applications/Utilities/Activity Monitor.app")
                    error = NSWorkspace.shared.open(monitor) ? nil : "Couldn’t open Activity Monitor."
                }
                Spacer()
                Text(health.processes?.incomplete == true ? "Some processes exited or couldn’t be measured." : "A dash means a reading is unavailable.")
                    .font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.trailing)
            }
        }
        .onChange(of: health.requestedIncident, initial: true) {
            guard let id = health.requestedIncident else { return }
            health.requestedIncident = nil
            inspect(id)
        }
        .onChange(of: health.requestedWriter?.main.instance, initial: true) {
            guard let writer = health.requestedWriter else { return }
            health.requestedWriter = nil
            metric = .writes
            if let live = health.processes?.apps.first(where: { $0.main.sameProcess(as: writer.main) }) {
                selected = .app(live)
            } else if health.processes?.background.contains(where: { $0.main.sameProcess(as: writer.main) }) == true {
                background = true
                persistent = false
                self.writer = writer
            } else {
                error = "This writer closed or is no longer readable."
            }
        }
        .sheet(item: $selected) { detail in
            switch detail {
            case .app(let app): AppHistory(app: app, health: health)
            case .workers: WorkerGroupsView(health: health)
            case .incidents(let id): IncidentReview(health: health, focus: id) { selected = .app($0) }
            }
        }
        .alert("Ask \(candidate?.name ?? "this app") to quit?",
               isPresented: Binding(get: { candidate != nil }, set: { if !$0 { candidate = nil } }),
               presenting: candidate) { app in
            Button("Cancel", role: .cancel) {}
            Button("Request Quit", role: .destructive) {
                error = app.requestQuit(health: health) ? nil : "The app changed or couldn’t be asked to quit."
            }
        } message: { app in
            Text("Save your work first. This sends a normal quit request to \(app.name) (PID \(String(app.id))). The app may ask you to save changes or stay open.")
        }
    }

    private func inspect(_ id: UUID) {
        if health.incidents.active.contains(where: { $0.id == id }),
           let live = health.incidents.liveApp(for: id, in: health.processes) {
            selected = .app(live)
        } else {
            selected = .incidents(id)
        }
    }

    private func check(_ app: ProcessLoad) {
        guard checking == nil, app.current != nil else {
            error = "This app is no longer available."
            return
        }
        error = nil
        checking = app.id
        result = "Checking \(app.name)…"
        Task {
            let response = await Task.detached(priority: .utility) { app.main.response() }.value
            checking = nil
            guard !background else { return }
            guard app.current != nil else {
                result = "The app changed or closed during the check."
                return
            }
            switch response {
            case .responded: result = "\(app.name) responded to the check."
            case .timeout: result = "\(app.name) may be unresponsive. Two checks timed out. Wait and check Activity Monitor before quitting."
            case .unavailable: result = "Couldn’t check \(app.name). Some apps don’t support this check."
            case .permission: result = "Response checks require Accessibility permission. You can check Activity Monitor instead."
            }
        }
    }

    private func row(_ app: ProcessLoad) -> some View {
        let current = background ? nil : app.current
        let cpu = app.formatted(.cpu)
        let memory = app.formatted(metric == .writes ? .writes : .memory)
        return HStack(spacing: 14) {
            HStack(spacing: 10) {
                if let icon = current?.icon {
                    Image(nsImage: icon).resizable().frame(width: 30, height: 30).accessibilityHidden(true)
                }
                VStack(alignment: .leading, spacing: 2) {
                    if background {
                        Text(app.name).font(.headline).lineLimit(1).truncationMode(.middle)
                    } else {
                        Button { selected = .app(app) } label: {
                            HStack(spacing: 5) {
                                Text(app.name).font(.headline).lineLimit(1).truncationMode(.middle)
                                Image(systemName: "chart.xyaxis.line").font(.caption)
                            }
                        }.buttonStyle(.link).accessibilityLabel("History and helpers for \(app.name)")
                    }
                    HStack(spacing: 5) {
                        Text("PID \(String(app.id))")
                        if app.helperCount > 0 { Text(app.helperCount == 1 ? "· 1 helper" : "· \(app.helperCount) helpers") }
                        if app.sustained { Text("· High CPU").foregroundStyle(.orange) }
                        if app.sustainedMemory { Text("· 1 GiB+").foregroundStyle(.secondary) }
                    }.font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
            }.frame(maxWidth: .infinity, alignment: .leading).help(current?.bundleURL?.path ?? app.name)
            Text(cpu).frame(width: 78, alignment: .trailing)
                .accessibilityLabel("CPU for \(app.name), \(cpu)")
            Text(memory).frame(width: 123, alignment: .trailing)
                .accessibilityLabel(metric == .writes ? "Disk writes for \(app.name), \(memory)" : "Resident memory for \(app.name), \(memory)")
            if !background {
                HStack {
                    Button { check(app) } label: { Image(systemName: "waveform.path.ecg") }
                        .disabled(current == nil || checking != nil)
                        .accessibilityLabel("Check response from \(app.name)")
                        .help("Check whether the app responds using Accessibility")
                    Button("Switch") {
                        error = app.current?.activate(options: []) == true ? nil : "Couldn’t switch to \(app.name)."
                    }.disabled(current == nil || current == NSRunningApplication.current).accessibilityLabel("Switch to \(app.name)")
                    Button("Quit…") { candidate = app }
                        .disabled(current.map(app.canQuit) != true).accessibilityLabel("Ask \(app.name) to quit")
                        .help("Quit is available for eligible third-party apps in Applications.")
                }.frame(width: 176)
            }
        }.monospacedDigit().padding(.horizontal, 16).frame(height: 52)
    }
}

struct AppHistory: View {
    let app: ProcessLoad
    let health: HealthMonitor
    @Environment(\.dismiss) private var dismiss
    @State private var minutes = 5

    var body: some View {
        TimelineView(.periodic(from: .now, by: 3)) { _ in
            content
        }
    }

    private var content: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text(app.name).font(.title2.bold()).lineLimit(1).truncationMode(.middle)
                Spacer()
                Picker("Sample window", selection: $minutes) {
                    ForEach([1, 5, 10], id: \.self) { Text("\($0) min") }
                }.pickerStyle(.segmented).labelsHidden().fixedSize()
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
            }
            if let report = health.processes,
               (0...ProcessReport.maximumGap).contains(Date.now.timeIntervalSince(report.date)),
               let live = report.apps.first(where: { $0.main.sameProcess(as: app.main) && $0.name == app.name }),
               live.current != nil {
                let earliest = report.date.addingTimeInterval(-Double(minutes * 60))
                let history = live.history.filter { $0.date >= earliest }
                HStack {
                    if let issue = health.incidents.active.first(where: { $0.instance == live.main.instance }) {
                        Label(issue.reason.rawValue, systemImage: "waveform.path.ecg").foregroundStyle(.orange)
                    } else {
                        Text("PID \(String(live.id))").foregroundStyle(.secondary)
                    }
                    Spacer()
                    AppAlertMenu(health: health, app: live)
                }
                HStack(spacing: 12) {
                    graph(history, metric: .cpu, color: .ocean)
                    graph(history, metric: .memory, color: .tide)
                }
                let written = report.recentWriters(since: earliest).first { $0.load.main.sameProcess(as: live.main) }?.bytes
                HStack {
                    Label("Disk writes", systemImage: "internaldrive")
                    Text(live.formatted(.writes)).monospacedDigit().fontWeight(.medium)
                    Spacer()
                    if let written { Text("\(bytes(written)) observed in this window") }
                }
                Text("\(history.count) local samples · Includes matched helpers. Memory can be shared. Writes span all disks, may be incomplete and can overwrite existing data.")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                Text("Matched helpers · \(live.helperCount)").font(.headline)
                if live.helpers.isEmpty {
                    ContentUnavailableView("No matched helpers", systemImage: "square.stack.3d.up",
                        description: Text("A helper needs both an app parent and an executable inside this app’s bundle."))
                } else {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 8) {
                            ForEach(live.helpers.sorted { $0.residentBytes > $1.residentBytes }) { helper in
                                HStack {
                                    Text(helper.name.isEmpty ? "Helper" : helper.name).lineLimit(1)
                                    Text("PID \(String(helper.id))").foregroundStyle(.secondary)
                                    Spacer()
                                    Text(helper.cpu?.formatted(.percent.precision(.fractionLength(1))) ?? "—")
                                    Text(NetworkUsage.rate(helper.writesPerSecond))
                                        .help("Disk writes per second")
                                    Text(helper.residentBytes.formatted(.byteCount(style: .memory)))
                                        .frame(width: 112, alignment: .trailing)
                                }.monospacedDigit()
                                Divider()
                            }
                        }.padding(14)
                    }.panel()
                }
            } else {
                ContentUnavailableView("App readings ended", systemImage: "pause.circle",
                    description: Text("This instance closed, is no longer readable, or has no recent sample."))
            }
        }.padding(22).frame(width: 640, height: 570)
    }

    private func graph(_ history: [ProcessLoad.Reading], metric: AppUsage.Metric, color: Color) -> some View {
        let readings = history.compactMap { point -> (Date, Double)? in
            let value = metric == .cpu ? point.cpu.map { $0 * 100 } : point.residentBytes.map(Double.init)
            return value.map { (point.date, $0) }
        }
        func display(_ value: Double) -> String {
            if metric == .cpu { return (value / 100).formatted(.percent.precision(.fractionLength(1))) }
            return Int64(clamping: UInt64(value)).formatted(.byteCount(style: .memory))
        }
        return VStack(alignment: .leading, spacing: 7) {
            Text(metric == .cpu ? "CPU" : "Resident memory").foregroundStyle(.secondary)
            if let first = readings.first, let last = readings.last, let peak = readings.map(\.1).max() {
                HStack {
                    Text(display(last.1)).font(.title2.bold())
                    Spacer()
                    Text("Peak \(display(peak))").font(.caption)
                }
                if readings.count > 1 {
                    Trace(values: readings.map(\.1), dates: readings.map(\.0), color: color).frame(height: 54)
                } else {
                    Text("Waiting for another reading…").font(.callout).frame(height: 54)
                }
                HStack {
                    Text(first.0, style: .time)
                    Spacer()
                    Text(last.0, style: .time)
                }.font(.caption).foregroundStyle(.secondary)
            } else {
                Text("Waiting for readings…").frame(height: 102)
            }
        }.monospacedDigit().padding(14).frame(maxWidth: .infinity).panel()
    }
}
