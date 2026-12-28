import SwiftUI
import Charts
import CoveCore

private func memoryBytes(_ count: Int64) -> String {
    count.formatted(.byteCount(style: .memory, allowedUnits: .all, spellsOutZero: false))
}

extension MacSample {
    var cpuText: String { cpu?.formatted(.percent.precision(.fractionLength(0))) ?? "—" }
    var memory: Double? { memoryUsed.map { Double($0) / Double(max(1, memoryTotal)) } }
    var memoryText: String { memory?.formatted(.percent.precision(.fractionLength(0))) ?? "—" }
    var swapText: String { swapUsed.map(memoryBytes) ?? "—" }
    var swapGiB: Double? { swapUsed.map { Double($0) / 1_073_741_824 } }
    var batteryIcon: String {
        let level = Int((min(1, max(0, battery ?? 0)) * 4).rounded()) * 25
        return "battery.\(level)percent"
    }
    var state: String {
        switch thermal {
        case .nominal: "Normal"
        case .fair: "Fair"
        case .serious: "Serious"
        case .critical: "Critical"
        @unknown default: "Unknown"
        }
    }
}

struct Trace: View {
    let values: [Double]
    var dates: [Date] = []
    let color: Color
    var fraction = false

    var body: some View {
        Canvas { context, size in
            guard let low = values.min(), let high = values.max(), values.count > 1, size.height > 6 else { return }
            let span = max(1, high - low)
            let start = dates.first ?? .distantPast
            let duration = dates.last?.timeIntervalSince(start) ?? 0
            let points = values.indices.map { index in
                let x = dates.count == values.count && duration > 0
                    ? dates[index].timeIntervalSince(start) / duration
                    : Double(index) / Double(values.count - 1)
                let y = fraction ? min(1, max(0, values[index])) : high == low ? 0.5 : (values[index] - low) / span
                return CGPoint(x: 3 + max(0, size.width - 6) * x, y: 3 + (1 - y) * (size.height - 6))
            }
            var path = Path()
            path.addLines(points)
            context.stroke(path, with: .color(color), style: StrokeStyle(lineWidth: 1.8, lineCap: .round, lineJoin: .round))
            if let last = points.last, let first = points.first {
                context.fill(Path(ellipseIn: CGRect(x: last.x-2.6, y: last.y-2.6, width: 5.2, height: 5.2)), with: .color(color))
                path.addLine(to: CGPoint(x: last.x, y: size.height))
                path.addLine(to: CGPoint(x: first.x, y: size.height))
                path.closeSubpath()
                context.fill(path, with: .linearGradient(Gradient(colors: [color.opacity(0.20), color.opacity(0.015)]),
                                                        startPoint: .zero, endPoint: CGPoint(x: 0, y: size.height)))
            }
        }.accessibilityHidden(true)
    }
}

struct Snapshot: View {
    let metrics: Metrics
    var body: some View {
        HStack(spacing: 0) {
            let s = metrics.latest
            metric("CPU load", "cpu", s?.cpuText ?? "—", .ocean, \.cpu)
            Divider().padding(.vertical, 19)
            metric("Memory", "memorychip", s?.memoryText ?? "—", .tide, \.memory)
            Divider().padding(.vertical, 19)
            metric("Thermal state", "thermometer.medium", s?.state ?? "—", .ocean, nil)
        }
    }

    private func metric(_ name: String, _ icon: String, _ value: String, _ color: Color,
                        _ key: KeyPath<MacSample, Double?>?) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 6) {
                Label(name, systemImage: icon).foregroundStyle(.secondary).lineLimit(1)
                Text(value).font(.system(size: 21, weight: .semibold)).monospacedDigit().lineLimit(1)
            }.layoutPriority(1)
            Spacer(minLength: 0)
            if let key {
                Trace(values: metrics.samples.suffix(30).compactMap { $0[keyPath: key] }, color: color, fraction: true)
                    .frame(maxWidth: 82, maxHeight: 38)
            } else if value != "—" {
                Image(systemName: "waveform.path.ecg").font(.system(size: 25))
                    .foregroundStyle(value == "Normal" ? color : .orange).accessibilityHidden(true)
            }
        }
        .padding(.horizontal, 18).frame(maxWidth: .infinity)
        .accessibilityElement(children: .combine)
    }
}

enum MonitorTab: String, CaseIterable {
    case system = "System"
    case apps = "Running Apps"
    case network = "Network"
    case health = "Health"
    case inbox = "Alert Inbox"
    case storage = "Storage"
    case diagnostics = "Disk Health"
    case devices = "Devices"
}

struct Monitor: View {
    let metrics: Metrics
    @AppStorage("showMenuMonitor") private var showMenuMonitor = true
    @Binding var tab: MonitorTab
    @State private var minutes = 1
    @State private var showTimeline = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Picker("System Monitor", selection: $tab) {
                ForEach(MonitorTab.allCases, id: \.self) { Text($0.rawValue) }
            }.labelsHidden().pickerStyle(.segmented).controlSize(.small).frame(maxWidth: 720)
            switch tab {
            case .system: system
            case .apps: AppUsageView(health: metrics.health)
            case .network: NetworkView(metrics: metrics)
            case .health: HealthView(metrics: metrics)
            case .inbox: AlertInboxView(metrics: metrics)
            case .storage: StorageTrendView(metrics: metrics)
            case .diagnostics: DiskDiagnosticsView(metrics: metrics).tint(.ocean)
            case .devices: ConnectedDevicesView(metrics: metrics).tint(.ocean)
            }
        }
    }

    @ViewBuilder private var system: some View {
        if let s = metrics.latest {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    HStack {
                        Text("\(s.chip)  ·  \(s.cores) CPU cores  ·  \(memoryBytes(s.memoryTotal)) memory")
                            .foregroundStyle(.secondary)
                        Spacer()
                        Picker("History", selection: $minutes) {
                            ForEach([1, 5, 10], id: \.self) { Text("\($0) min") }
                        }.labelsHidden().pickerStyle(.segmented).fixedSize()
                    }
                    HStack(spacing: 12) {
                        graph("CPU load", s.cpuText, .ocean, \.cpu)
                        graph("Memory in use", s.memoryText, .tide, \.memory)
                        graph("Swap in GiB", s.swapText, .teal, \.swapGiB, percent: false)
                    }
                    Text("Recorded every two seconds while awake. Swap is disk space used for memory. A high reading alone can persist after pressure subsides.")
                        .foregroundStyle(.secondary).font(.callout)
                    HStack {
                        if let advice = metrics.health.processAdvice {
                            Label(advice, systemImage: "cpu").foregroundStyle(.orange)
                        } else {
                            Label("Memory pressure · \(metrics.health.pressureText)", systemImage: "memorychip")
                        }
                        Spacer()
                        Button("Review Running Apps") {
                            metrics.health.requestedIncident = metrics.health.incidents.active.first?.id
                            tab = .apps
                        }
                    }
                    HStack(spacing: 12) {
                        Image(systemName: "clock.arrow.circlepath").font(.title2).foregroundStyle(Color.ocean)
                        VStack(alignment: .leading, spacing: 3) {
                            Text("Performance Timeline").font(.headline)
                            Text(timelineSummary).font(.callout).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button(metrics.health.timeline.enabled ? "View Timeline…" : "Set Up Timeline…") {
                            showTimeline = true
                        }
                        .sheet(isPresented: $showTimeline) {
                            PerformanceTimelineView(health: metrics.health, tab: $tab)
                        }
                    }.padding(16).panel()
                    VStack(spacing: 14) {
                        stat("Physical memory in use", "memorychip", s.memoryUsed.map(memoryBytes) ?? "Unavailable")
                        Divider()
                        stat("Thermal state", "thermometer.medium", s.state)
                        Divider()
                        stat("Time awake since startup", "clock", Duration.seconds(s.uptime).formatted(.time(pattern: .hourMinuteSecond)))
                        if let battery = s.battery {
                            Divider()
                            let source = s.onAC.map { $0 ? "Power adapter" : "On battery" } ?? "Battery"
                            stat(source, s.batteryIcon, battery.formatted(.percent.precision(.fractionLength(0))))
                        }
                    }.padding(20).panel()
                    if s.battery != nil { BatteryPanel(monitor: metrics.health) }
                    Toggle("Show CPU load in the menu bar", isOn: $showMenuMonitor)
                        .toggleStyle(.switch).frame(maxWidth: .infinity, alignment: .leading)
                }.padding(1)
            }
        } else {
            ProgressView()
        }
    }

    private var timelineSummary: String {
        let timeline = metrics.health.timeline
        if let problem = metrics.health.timelineProblem { return problem }
        guard timeline.enabled else { return "Compare readings during slowdowns with seven days of optional local history." }
        let active = timeline.episodes.filter { $0.status == .active }.count
        return "Recording locally · \(active) active · \(timeline.episodes.count) recorded in the last seven days"
    }

    private func stat(_ name: String, _ icon: String, _ value: String) -> some View {
        HStack {
            Label(name, systemImage: icon)
            Spacer()
            Text(value).fontWeight(.semibold).monospacedDigit()
        }
    }

    private func graph(_ name: String, _ text: String, _ color: Color, _ key: KeyPath<MacSample, Double?>,
                       percent: Bool = true) -> some View {
        let now = metrics.samples.last?.date ?? .now
        let seconds = Double(minutes * 60)
        var end = now
        let history = metrics.samples.reversed().prefix { sample in
            defer { end = sample.date }
            return now.timeIntervalSince(sample.date) <= seconds && (0...10).contains(end.timeIntervalSince(sample.date))
                && sample[keyPath: key] != nil
        }.reversed()
        let upper = percent ? 100.0 : max(1, (history.compactMap(\.swapGiB).max() ?? 0).rounded(.up))
        let unit: LocalizedStringKey = percent ? "Percent" : "GiB"
        return VStack(alignment: .leading, spacing: 8) {
            Text(name).font(.headline).foregroundStyle(.secondary)
            Text(text).font(.system(size: 24, weight: .bold, design: .rounded)).monospacedDigit()
                .lineLimit(1).minimumScaleFactor(0.8)
            Chart(history, id: \.date) { sample in
                if let value = sample[keyPath: key] {
                    let x = sample.date.timeIntervalSince(now)
                    let y = value * (percent ? 100 : 1)
                    AreaMark(x: .value("Seconds", x), y: .value(unit, y))
                        .foregroundStyle(LinearGradient(colors: [color.opacity(0.25), color.opacity(0.02)], startPoint: .top, endPoint: .bottom))
                    LineMark(x: .value("Seconds", x), y: .value(unit, y)).foregroundStyle(color)
                    if x == 0 {
                        PointMark(x: .value("Seconds", x), y: .value(unit, y)).foregroundStyle(color)
                    }
                }
            }
            .chartXScale(domain: -seconds...0).chartYScale(domain: 0...upper)
            .chartXAxis(.hidden)
            .chartYAxis { AxisMarks(values: [0, upper / 2, upper]) }
            .frame(height: 108)
            HStack { Text("\(minutes) min ago"); Spacer(); Text("Now") }.font(.caption).foregroundStyle(.secondary)
        }.padding(14).panel()
    }
}

struct BatteryPanel: View {
    let monitor: HealthMonitor
    @State private var health: BatteryHealth?
    @State private var loading = true

    var body: some View {
        HStack(spacing: 14) {
            Label("Battery health", systemImage: "battery.100percent").font(.headline)
            Spacer()
            if loading {
                ProgressView().controlSize(.small)
            } else if let health {
                if let condition = health.condition { Text(condition).fontWeight(.medium) }
                if let capacity = health.capacity { Text("\(capacity)% maximum capacity") }
                if let cycles = health.cycles { Text("\(cycles.formatted()) cycles") }
            } else { Text("Unavailable").foregroundStyle(.secondary) }
        }.monospacedDigit().padding(16).panel()
        .task {
            let result = await Task.detached(priority: .utility) { BatteryHealth.read() }.value
            guard !Task.isCancelled else { return }
            health = result
            monitor.batteryReading = MacHealth.battery(result, at: .now)
            loading = false
        }
    }
}
