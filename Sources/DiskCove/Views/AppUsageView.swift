import SwiftUI
import ServiceManagement
import CoveCore

struct RunningApp: Identifiable {
    let id: NSRunningApplication
    let pid: pid_t
    let name: String
    let sample: AppUsage?
    let cpu: Double?

    @MainActor static func snapshot(previous: [Self]) -> [Self] {
        let old = Dictionary(previous.compactMap { row in row.sample.map { (row.pid, $0) } },
                             uniquingKeysWith: { first, _ in first })
        return NSWorkspace.shared.runningApplications.compactMap { app in
            let pid = app.processIdentifier
            guard app.activationPolicy == .regular, !app.isTerminated, pid > 1 else { return nil }
            let sample = AppUsage.read(pid: pid)
            return Self(id: app, pid: pid, name: app.localizedName ?? "App \(pid)",
                        sample: sample, cpu: sample?.cpu(since: old[pid]))
        }
    }

    static func ranked(_ rows: [Self], by metric: AppUsage.Metric) -> [Self] {
        rows.sorted {
            let a = metric.value(for: $0.sample, cpu: $0.cpu) ?? -1
            let b = metric.value(for: $1.sample, cpu: $1.cpu) ?? -1
            return a == b ? $0.name.localizedStandardCompare($1.name) == .orderedAscending : a > b
        }
    }

    func reading(_ metric: AppUsage.Metric) -> String {
        switch metric {
        case .memory: sample?.residentBytes.formatted(.byteCount(style: .memory)) ?? "—"
        case .cpu: cpu?.formatted(.percent.precision(.fractionLength(1))) ?? "—"
        }
    }

    var current: NSRunningApplication? {
        guard let app = NSRunningApplication(processIdentifier: pid), app == id,
              app.activationPolicy == .regular, !app.isTerminated else { return nil }
        return app
    }

    var canQuit: Bool {
        sample != nil && id != NSRunningApplication.current
            && AppUsage.allowsQuit(bundleID: id.bundleIdentifier, location: id.bundleURL)
    }

    func requestQuit() -> Bool {
        guard canQuit, let app = current, let sample, let fresh = AppUsage.read(pid: pid),
              fresh.sameProcess(as: sample) else { return false }
        return app.terminate()
    }
}

struct AppUsageView: View {
    @State private var rows: [RunningApp] = []
    @State private var metric = AppUsage.Metric.memory
    @State private var candidate: RunningApp?
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Running apps").font(.title2.bold())
                Spacer()
                Picker("Sort by", selection: $metric) {
                    ForEach(AppUsage.Metric.allCases, id: \.self) { Text($0.rawValue) }
                }.pickerStyle(.segmented).fixedSize()
                Button { error = nil; refresh() } label: { Image(systemName: "arrow.clockwise") }
                    .accessibilityLabel("Refresh running apps").help("Refresh running apps")
            }
            Text("Main processes only, excluding helpers. Updated every three seconds. 100% CPU equals one core.")
                .foregroundStyle(.secondary).font(.callout).fixedSize(horizontal: false, vertical: true)
            if rows.isEmpty {
                ContentUnavailableView("No running apps found", systemImage: "macwindow")
            } else {
                VStack(spacing: 0) {
                    HStack(spacing: 14) {
                        Text("Application").frame(maxWidth: .infinity, alignment: .leading)
                        Text("CPU").frame(width: 78, alignment: .trailing)
                        Text("Resident memory").frame(width: 123, alignment: .trailing)
                        Text("Actions").frame(width: 134)
                    }.font(.callout.weight(.medium)).foregroundStyle(.secondary)
                        .padding(.horizontal, 16).frame(height: 36)
                    Divider()
                    ScrollView {
                        LazyVStack(spacing: 0) {
                            ForEach(RunningApp.ranked(rows, by: metric)) { app in
                                row(app)
                                Divider().padding(.leading, 56)
                            }
                        }
                    }
                }.panel()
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
                Text("A dash means a sample is pending or unavailable.")
                    .font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.trailing)
            }
        }
        .task {
            while !Task.isCancelled {
                if candidate == nil { refresh() }
                try? await Task.sleep(for: .seconds(3))
            }
        }
        .alert("Ask \(candidate?.name ?? "this app") to quit?",
               isPresented: Binding(get: { candidate != nil }, set: { if !$0 { candidate = nil } }),
               presenting: candidate) { app in
            Button("Cancel", role: .cancel) {}
            Button("Request Quit", role: .destructive) {
                error = app.requestQuit() ? nil : "The app changed or couldn’t be asked to quit."
            }
        } message: { app in
            Text("Save your work first. This sends a normal quit request to \(app.name) (PID \(String(app.pid))). The app may ask you to save changes or stay open.")
        }
    }

    private func refresh() {
        rows = RunningApp.snapshot(previous: rows)
    }

    private func row(_ app: RunningApp) -> some View {
        let cpu = app.reading(.cpu)
        let memory = app.reading(.memory)
        return HStack(spacing: 14) {
            HStack(spacing: 10) {
                if let icon = app.id.icon {
                    Image(nsImage: icon).resizable().frame(width: 30, height: 30).accessibilityHidden(true)
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text(app.name).font(.headline).lineLimit(1).truncationMode(.middle)
                    Text("PID \(String(app.pid))").font(.caption).foregroundStyle(.secondary)
                }
            }.frame(maxWidth: .infinity, alignment: .leading).help(app.id.bundleURL?.path ?? app.name)
            Text(cpu).frame(width: 78, alignment: .trailing)
                .accessibilityLabel("CPU for \(app.name), \(cpu)")
            Text(memory).frame(width: 123, alignment: .trailing)
                .accessibilityLabel("Resident memory for \(app.name), \(memory)")
            HStack {
                Button("Switch") {
                    error = app.current?.activate(options: []) == true ? nil : "Couldn’t switch to \(app.name)."
                }.disabled(app.id == NSRunningApplication.current).accessibilityLabel("Switch to \(app.name)")
                Button("Quit…") { candidate = app }
                    .disabled(!app.canQuit).accessibilityLabel("Ask \(app.name) to quit")
                    .help("Quit is available for eligible third-party apps in Applications.")
            }.frame(width: 134)
        }.monospacedDigit().padding(.horizontal, 16).frame(height: 52)
    }
}
