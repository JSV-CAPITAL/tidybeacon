import SwiftUI
import Charts
import CoveCore

extension NetworkUsage {
    var status: String {
        switch state {
        case .active: "Connected"
        case .sampling: "Measuring…"
        case .offline: "No connection"
        case .unavailable: "Rates unavailable"
        }
    }

    static func rate(_ value: Int64?) -> String {
        value.map { bytes($0) + "/s" } ?? "—"
    }
}

struct NetworkView: View {
    let metrics: Metrics

    var body: some View {
        if let current = metrics.latest?.network {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    HStack {
                        Text("Network activity").font(.title2.bold())
                        Spacer()
                        if let interface = current.interface {
                            Text(interface).foregroundStyle(.secondary)
                        }
                        Text(current.status).fontWeight(.medium)
                    }
                    if current.state == .active {
                        let history = metrics.samples.reversed().prefix {
                            $0.network.state == .active && current.date.timeIntervalSince($0.network.date) <= 60
                        }.reversed().map(\.network)
                        HStack(spacing: 16) {
                            graph("Download", "arrow.down.circle.fill", .ocean, history, \.download)
                            graph("Upload", "arrow.up.circle.fill", .teal, history, \.upload)
                        }
                    } else if current.state == .sampling {
                        ProgressView("Measuring transfer rates…").frame(maxWidth: .infinity, minHeight: 180)
                    } else {
                        ContentUnavailableView(current.state == .offline ? "No active network path" : "Traffic counters unavailable",
                            systemImage: "network.slash", description: Text("Monitoring resumes automatically when macOS reports a supported Wi-Fi or Ethernet connection."))
                            .frame(minHeight: 180)
                    }
                    VStack(alignment: .leading, spacing: 14) {
                        Text("Measured this session").font(.headline)
                        Divider()
                        LabeledContent("Received", value: bytes(current.received))
                        LabeledContent("Sent", value: bytes(current.sent))
                    }.monospacedDigit().padding(18).panel()
                    Text("Samples the preferred Wi-Fi or Ethernet interface every two seconds, including local transfers. Totals skip gaps and reset on quit. Connection status comes from macOS. TidyBeacon sends no test traffic.")
                        .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }.padding(1)
            }
        } else { ProgressView() }
    }

    private func graph(_ title: String, _ icon: String, _ color: Color, _ history: [NetworkUsage],
                       _ key: KeyPath<NetworkUsage, Int64?>) -> some View {
        let now = history.last?.date ?? .now
        let peak = history.compactMap { $0[keyPath: key] }.max() ?? 0
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label(title, systemImage: icon).font(.headline).foregroundStyle(color)
                Spacer()
                Text("Peak \(NetworkUsage.rate(peak))").font(.caption).foregroundStyle(.secondary)
            }
            Text(NetworkUsage.rate(history.last?[keyPath: key]))
                .font(.system(size: 28, weight: .bold, design: .rounded)).monospacedDigit()
            Chart(history, id: \.date) { item in
                if let value = item[keyPath: key] {
                    let x = item.date.timeIntervalSince(now)
                    AreaMark(x: .value("Seconds", x), y: .value("Bytes per second", value))
                        .foregroundStyle(LinearGradient(colors: [color.opacity(0.25), color.opacity(0.02)], startPoint: .top, endPoint: .bottom))
                    LineMark(x: .value("Seconds", x), y: .value("Bytes per second", value)).foregroundStyle(color)
                    if x == 0 {
                        PointMark(x: .value("Seconds", x), y: .value("Bytes per second", value)).foregroundStyle(color)
                    }
                }
            }
            .chartXScale(domain: -60.0...0).chartYScale(domain: 0...max(1, peak))
            .chartXAxis(.hidden).chartYAxis(.hidden)
            .frame(height: 108)
            HStack { Text("1 min ago"); Spacer(); Text("Now") }.font(.caption).foregroundStyle(.secondary)
        }.padding(18).panel()
    }
}
