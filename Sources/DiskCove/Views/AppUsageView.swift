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

    func requestQuit() -> Bool {
        guard let app = current, canQuit(app) else { return false }
        return app.terminate()
    }
}

struct AppUsageView: View {
    let health: HealthMonitor
    @State private var background = false
    @State private var query = ""
    @State private var checking: pid_t?
    @State private var result: String?
    private var rows: [ProcessLoad] {
        guard let report = health.processes else { return [] }
        let all = background ? report.background : report.apps
        return all.filter { query.isEmpty || $0.name.localizedCaseInsensitiveContains(query) || String($0.id).contains(query) }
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
            Text(background
                 ? "Other readable processes in your account. Grouped helpers appear with their apps. Review unfamiliar items in Activity Monitor."
                 : "Includes identified helper processes. 100% CPU equals one core. Resident memory can include shared pages.")
                .foregroundStyle(.secondary).font(.callout).fixedSize(horizontal: false, vertical: true)
            if let advice = health.processAdvice, !background {
                Label(advice, systemImage: "cpu").foregroundStyle(.orange)
            }
            if health.processes == nil {
                ProgressView("Measuring processes…")
            } else if rows.isEmpty {
                ContentUnavailableView(query.isEmpty ? "No readable processes found" : "No matching processes", systemImage: "macwindow")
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
        .alert("Ask \(candidate?.name ?? "this app") to quit?",
               isPresented: Binding(get: { candidate != nil }, set: { if !$0 { candidate = nil } }),
               presenting: candidate) { app in
            Button("Cancel", role: .cancel) {}
            Button("Request Quit", role: .destructive) {
                error = app.requestQuit() ? nil : "The app changed or couldn’t be asked to quit."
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
                    Text(app.name).font(.headline).lineLimit(1).truncationMode(.middle)
                    HStack(spacing: 5) {
                        Text("PID \(String(app.id))")
                        if app.helperCount > 0 { Text(app.helperCount == 1 ? "· 1 helper" : "· \(app.helperCount) helpers") }
                        if app.sustained { Text("· High CPU").foregroundStyle(.orange) }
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
