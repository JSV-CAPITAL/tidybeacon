import Charts
import CoveCore
import SwiftUI

extension TrackedFolder {
    var name: String {
        switch self {
        case .downloads: "Downloads"
        case .xcode: "Xcode DerivedData"
        case .docker: "Docker Desktop VM data"
        case .movies: "Movies"
        case .colima: "Colima VMs"
        case .lima: "Lima VMs"
        case .runs: "Codex test runs"
        case .worktrees: "Codex worktrees"
        case .ollama: "Ollama models"
        case .lmStudio: "LM Studio models"
        case .huggingFace: "Hugging Face models"
        case .codex: "Codex cache"
        case .cursor: "Cursor cache"
        case .claude: "Claude cache"
        case .gemini: "Gemini cache"
        case .chrome: "Chrome cache"
        case .slack: "Slack cache"
        case .vscode: "VS Code cache"
        }
    }
}

struct StorageTrendView: View {
    let metrics: Metrics
    private var trends: StorageTrends { metrics.trends }
    @State private var days = 7
    @State private var confirming = false

    private var end: Date { trends.current?.date ?? .now }
    private var start: Date { end.addingTimeInterval(-Double(days) * 86_400) }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                HStack {
                    Text("Storage history").font(.title2.bold())
                    Spacer()
                    Picker("History range", selection: $days) {
                        ForEach([7, 30, 90], id: \.self) { days in Text("\(days) days").tag(days) }
                    }.pickerStyle(.segmented).labelsHidden().frame(width: 250)
                }
                if let warning = trends.warning {
                    Label(warning, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                }
                graph
                HStack {
                    Picker("Flag a drop of", selection: Binding(get: { trends.limitGB }, set: { trends.limitGB = $0 })) {
                        ForEach(StorageTrends.limits, id: \.self) { size in Text("\(size) GB").tag(size) }
                    }.fixedSize()
                    Text("within 24 hours").foregroundStyle(.secondary)
                    Spacer()
                    Toggle("Record history", isOn: Binding(get: { trends.recording }, set: { on in
                        trends.setRecording(on)
                        if on { metrics.refresh() }
                    })).toggleStyle(.switch)
                }
                if let alert = trends.alert {
                    Label(alert, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                }
                folders
                HStack(spacing: 18) {
                    Text("Hourly free space and optional folder sizes stay on this Mac for up to 90 days. DiskCove saves no filenames here. Pausing keeps existing history.")
                        .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    Spacer()
                    Button("Clear History…") { confirming = true }
                }
            }.disabled(trends.clearing).padding(1)
        }
        .confirmationDialog("Clear storage history and pause recording?", isPresented: $confirming, titleVisibility: .visible) {
            Button("Clear and Pause", role: .destructive) { trends.clear() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This removes the saved storage readings and folder choices. Your files and Activity stay in place.")
        }
    }

    private var graph: some View {
        var points = trends.history.points.filter { $0.date >= start }
        if let current = trends.current, points.last?.date != current.date { points.append(current) }
        return VStack(alignment: .leading, spacing: 12) {
            if let first = points.first, let last = points.last {
                HStack(alignment: .firstTextBaseline) {
                    Text("\(bytes(last.free)) free").font(.title.bold()).monospacedDigit()
                    Spacer()
                    if points.count > 1 {
                        Text("\(signed(last.free - first.free)) since \(first.date.formatted(date: .abbreviated, time: .shortened))")
                            .foregroundStyle(.secondary)
                    }
                }
                Chart(points, id: \.date) { point in
                    let time = PlottableValue.value("Date", point.date)
                    let space = PlottableValue.value("GB free", Double(point.free) / 1e9)
                    LineMark(x: time, y: space).foregroundStyle(Color.ocean)
                    if point.date == last.date { PointMark(x: time, y: space).foregroundStyle(Color.ocean) }
                }
                .chartXScale(domain: start...end)
                .chartYScale(domain: .automatic(includesZero: false))
                .chartYAxis {
                    AxisMarks(position: .leading, values: .automatic(desiredCount: 4))
                }
                .chartXAxis {
                    AxisMarks(values: .automatic(desiredCount: 5)) { _ in
                        AxisGridLine()
                        AxisValueLabel(format: .dateTime.month(.abbreviated).day())
                    }
                }
                .frame(height: 130)
                Text("Free space in GB · \(points.count == 1 ? "First reading" : "Last reading") \(last.date.formatted(date: .abbreviated, time: .shortened))")
                    .font(.callout).foregroundStyle(.secondary)
            } else {
                ContentUnavailableView("No readings in this period", systemImage: "chart.xyaxis.line",
                    description: Text(trends.recording ? "Waiting for a valid disk reading." : "Resume recording to start a new history."))
                    .frame(height: 190)
            }
        }.padding(16).panel()
    }

    private var folders: some View {
        let changes = trends.history.changes(since: start, until: .now)
        let ranked = TrackedFolder.allCases.filter(trends.watching.contains).sorted {
            (changes[$0] ?? .min) > (changes[$1] ?? .min)
        }
        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("App and folder growth").font(.headline)
                Spacer()
                if trends.measuring { ProgressView().controlSize(.small) }
                Button("Measure Now") { trends.measureFolders() }
                    .disabled(trends.watching.isEmpty || trends.measuring)
                Menu("Choose Folders") {
                    ForEach(TrackedFolder.allCases, id: \.self) { folder in
                        Toggle(folder.name, isOn: Binding(get: { trends.watching.contains(folder) },
                            set: { trends.setWatching(folder, enabled: $0) }))
                    }
                }.fixedSize()
            }.disabled(!trends.recording)
            Text("Selected folders are measured locally every six hours while DiskCove runs. macOS may ask for access. Deselect a folder to forget its readings.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if let largest = ranked.first(where: { !trends.unavailable.contains($0) }),
               let change = changes[largest], change > 0 {
                Label("Largest measured increase · \(largest.name) +\(bytes(change))",
                      systemImage: "chart.line.uptrend.xyaxis").foregroundStyle(Color.ocean)
            }
            ForEach(ranked, id: \.self) { folder in
                Divider()
                folderRow(folder)
            }
            if !trends.watching.isEmpty {
                Text("Folder changes use allocated sizes and may not explain the entire disk change. Unavailable folders may be missing, unreadable or excluded by the Ignore List.")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }.padding(16).panel()
    }

    private func folderRow(_ folder: TrackedFolder) -> some View {
        let readings = trends.history.measurements.filter { $0.folder == folder && $0.date >= start }
        let url = folder.location(in: trends.home)
        return HStack(spacing: 12) {
            Label(folder.name, systemImage: "folder").help(shortPath(url))
            Spacer()
            if trends.unavailable.contains(folder) {
                Text("Unavailable").foregroundStyle(.secondary)
            } else if let first = readings.first, let last = readings.last {
                VStack(alignment: .trailing, spacing: 3) {
                    Text(bytes(last.bytes)).fontWeight(.medium)
                    Text(last.date.formatted(date: .abbreviated, time: .shortened)).font(.caption).foregroundStyle(.secondary)
                }
                VStack(alignment: .trailing, spacing: 3) {
                    if readings.count > 1 {
                        Text(signed(last.bytes - first.bytes)).foregroundStyle(last.bytes > first.bytes ? Color.orange : .secondary)
                        Text("Since \(first.date.formatted(date: .abbreviated, time: .shortened))").font(.caption).foregroundStyle(.secondary)
                    } else {
                        Text("First reading").font(.callout).foregroundStyle(.secondary)
                    }
                }
                RevealButton(url: url)
            } else {
                Text(trends.measuring ? "Measuring…" : "No readings in this period").foregroundStyle(.secondary)
            }
        }.monospacedDigit().padding(.vertical, 3)
    }

    private func signed(_ size: Int64) -> String {
        (size > 0 ? "+" : size < 0 ? "−" : "") + bytes(abs(size))
    }
}
