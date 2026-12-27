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

    func canQuit(_ app: NSRunningApplication) -> Bool {
        app != NSRunningApplication.current && AppUsage.allowsQuit(bundleID: app.bundleIdentifier, location: app.bundleURL)
    }

    func requestQuit(health: HealthMonitor) -> Bool {
        guard let app = current, canQuit(app) else { return false }
        guard app.terminate() else { return false }
        health.trackQuit(app, name: name)
        return true
    }
}

struct AppUsageView: View {
    let health: HealthMonitor
    @State private var background = false
    @State private var persistent = false
    @State private var selected: ProcessLoad?
    @State private var query = ""
    @State private var checking: pid_t?
    @State private var result: String?
    private var rows: [ProcessLoad] {
        guard let report = health.processes else { return [] }
        let all = background ? report.background : report.apps
        return all.filter { row in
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
                Picker("Processes", selection: $background) {
                    Text("Apps").tag(false)
                    Text("Background").tag(true)
                }.labelsHidden().pickerStyle(.segmented).fixedSize()
                TextField("Name or PID", text: $query).textFieldStyle(.roundedBorder)
                Spacer()
                Picker("Sort by", selection: $metric) {
                    ForEach(AppUsage.Metric.allCases, id: \.self) { Text($0.rawValue) }
                }.pickerStyle(.segmented).fixedSize()
                Button { error = nil; result = nil; health.refreshProcesses() } label: { Image(systemName: "arrow.clockwise") }
                    .accessibilityLabel("Refresh running apps").help("Refresh running apps")
            }
            HStack {
                Toggle("Sustained load", isOn: $persistent).toggleStyle(.checkbox)
                Text(persistent ? "At least 80% of a CPU core or 1 GiB of resident memory for a minute. High usage can be normal."
                     : background ? "Other processes in your account. Matched helpers appear under their apps."
                     : "Choose an app for its history and helpers. 100% CPU equals one core. Resident memory can include shared pages.")
                    .foregroundStyle(.secondary).font(.callout).fixedSize(horizontal: false, vertical: true)
            }
            if let advice = health.processAdvice, !background {
                Label(advice, systemImage: "cpu").foregroundStyle(.orange)
            }
            if health.processes == nil {
                ProgressView("Measuring processes…")
            } else if rows.isEmpty {
                ContentUnavailableView(query.isEmpty && !persistent ? "No readable processes found" : "No matching processes", systemImage: "macwindow")
            } else {
                VStack(spacing: 0) {
                    HStack(spacing: 14) {
                        Text(background ? "Process" : "Application").frame(maxWidth: .infinity, alignment: .leading)
                        Text("CPU").frame(width: 78, alignment: .trailing)
                        Text("Resident memory").frame(width: 123, alignment: .trailing)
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
        .onChange(of: background) { query = ""; result = nil; error = nil }
        .sheet(item: $selected) { app in AppHistory(app: app, health: health) }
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
        let memory = app.formatted(.memory)
        return HStack(spacing: 14) {
            HStack(spacing: 10) {
                if let icon = current?.icon {
                    Image(nsImage: icon).resizable().frame(width: 30, height: 30).accessibilityHidden(true)
                }
                VStack(alignment: .leading, spacing: 2) {
                    if background {
                        Text(app.name).font(.headline).lineLimit(1).truncationMode(.middle)
                    } else {
                        Button { selected = app } label: {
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
                .accessibilityLabel("Resident memory for \(app.name), \(memory)")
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

private struct AppHistory: View {
    let app: ProcessLoad
    let health: HealthMonitor
    @Environment(\.dismiss) private var dismiss
    @State private var minutes = 5

    var body: some View {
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
               let live = report.apps.first(where: { $0.main.sameProcess(as: app.main) && $0.name == app.name }) {
                let earliest = report.date.addingTimeInterval(-Double(minutes * 60))
                let history = live.history.filter { $0.date >= earliest }
                HStack(spacing: 12) {
                    graph(history, metric: .cpu, color: .ocean)
                    graph(history, metric: .memory, color: .tide)
                }
                Text("\(history.count) samples for this launch · History stays in memory. CPU includes helpers with consecutive samples. Resident memory can include shared pages.")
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
                    description: Text("This instance closed or is no longer readable."))
            }
        }.padding(22).frame(width: 620, height: 480)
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
