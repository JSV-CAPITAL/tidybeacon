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

struct Snapshot: View {
    let metrics: Metrics
    var body: some View {
        HStack(spacing: 0) {
            let s = metrics.latest
            metric("CPU load", "cpu", s?.cpuText ?? "—", .ocean, s?.cpu)
            Divider().padding(.vertical, 19)
            metric("Memory", "memorychip", s?.memoryText ?? "—", .purple, s?.memory)
            Divider().padding(.vertical, 19)
            metric("Thermal state", "thermometer.medium", s?.state ?? "—", .teal, nil)
        }
    }

    private func metric(_ name: String, _ icon: String, _ value: String, _ color: Color, _ load: Double?) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 6) {
                Label(name, systemImage: icon).foregroundStyle(.secondary)
                Text(value).font(.system(size: 22, weight: .semibold, design: .rounded))
            }
            Spacer()
            if let load {
                ZStack {
                    Circle().stroke(color.opacity(0.14), lineWidth: 6)
                    Circle().trim(from: 0, to: min(1, load))
                        .stroke(color, style: StrokeStyle(lineWidth: 6, lineCap: .round))
                        .rotationEffect(.degrees(-90))
                }.frame(width: 39, height: 39).accessibilityHidden(true)
            } else if name == "Thermal state" {
                Image(systemName: "waveform.path.ecg").font(.system(size: 30))
                    .foregroundStyle(value == "Normal" ? color : .orange).accessibilityHidden(true)
            }
        }
        .padding(.horizontal, 20).frame(maxWidth: .infinity)
        .accessibilityElement(children: .combine)
    }
}

enum MonitorTab: String, CaseIterable {
    case system = "System"
    case apps = "Running Apps"
    case network = "Network"
    case health = "Health"
    case storage = "Storage"
}

struct Monitor: View {
    let metrics: Metrics
    @AppStorage("showMenuMonitor") private var showMenuMonitor = true
    @Binding var tab: MonitorTab

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Picker("System Monitor", selection: $tab) {
                ForEach(MonitorTab.allCases, id: \.self) { Text($0.rawValue) }
            }.labelsHidden().pickerStyle(.segmented).frame(width: 500)
            switch tab {
            case .system: system
            case .apps: AppUsageView()
            case .network: NetworkView(metrics: metrics)
            case .health: HealthView(metrics: metrics)
            case .storage: StorageTrendView(metrics: metrics)
            }
        }
    }

    @ViewBuilder private var system: some View {
        if let s = metrics.latest {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    Text("\(s.chip)  ·  \(s.cores) CPU cores  ·  \(memoryBytes(s.memoryTotal)) memory")
                        .foregroundStyle(.secondary)
                    HStack(spacing: 16) {
                        graph("CPU load", s.cpuText, .ocean, \.cpu)
                        graph("Memory in use", s.memoryText, .purple, \.memory)
                    }
                    Text("Samples every two seconds. Memory estimates include wired and compressed pages and exclude file caches.")
                        .foregroundStyle(.secondary).font(.callout)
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
                    if s.battery != nil { BatteryPanel() }
                    Toggle("Show CPU load in the menu bar", isOn: $showMenuMonitor)
                        .toggleStyle(.switch).frame(maxWidth: .infinity, alignment: .leading)
                }.padding(1)
            }
        } else {
            ProgressView()
        }
    }

    private func stat(_ name: String, _ icon: String, _ value: String) -> some View {
        HStack {
            Label(name, systemImage: icon)
            Spacer()
            Text(value).fontWeight(.semibold).monospacedDigit()
        }
    }

    private func graph(_ name: String, _ text: String, _ color: Color, _ key: KeyPath<MacSample, Double?>) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(name).font(.headline).foregroundStyle(.secondary)
            Text(text).font(.system(size: 28, weight: .bold, design: .rounded)).monospacedDigit()
            Chart(Array(metrics.samples.enumerated()), id: \.offset) { offset, sample in
                if let value = sample[keyPath: key] {
                    let x = (offset + 1 - metrics.samples.count) * 2
                    AreaMark(x: .value("Seconds", x), y: .value("Percent", value * 100))
                        .foregroundStyle(LinearGradient(colors: [color.opacity(0.25), color.opacity(0.02)], startPoint: .top, endPoint: .bottom))
                    LineMark(x: .value("Seconds", x), y: .value("Percent", value * 100)).foregroundStyle(color)
                    if x == 0 {
                        PointMark(x: .value("Seconds", x), y: .value("Percent", value * 100)).foregroundStyle(color)
                    }
                }
            }
            .chartXScale(domain: -60...0).chartYScale(domain: 0...100)
            .chartXAxis(.hidden)
            .chartYAxis { AxisMarks(values: [0, 50, 100]) }
            .frame(height: 108)
            HStack { Text("1 min ago"); Spacer(); Text("Now") }.font(.caption).foregroundStyle(.secondary)
        }.padding(18).panel()
    }
}

struct BatteryPanel: View {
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
            health = await Task.detached(priority: .utility) { BatteryHealth.read() }.value
            loading = false
        }
    }
}
