import Foundation

/// Retain only the evidence shown by Smart Scan. The monitor owns the full, live timeline.
public struct CarePerformance: Sendable {
    public enum Pressure: String, Codable, Sendable {
        case unknown = "Unknown"
        case normal = "Normal"
        case warning = "Warning"
        case critical = "Critical"

        public var elevated: Bool { self == .warning || self == .critical }
    }

    public struct Context: Sendable {
        let report: ProcessReport?
        let pressure: Pressure
        let systemCPU: Double?
        public let swapUsed: Int64?

        public init(report: ProcessReport? = nil, pressure: Pressure = .unknown, systemCPU: Double? = nil,
                    swapUsed: Int64? = nil) {
            self.report = report
            self.pressure = pressure
            self.systemCPU = systemCPU
            self.swapUsed = swapUsed
        }
    }

    public let date: Date
    public let pressure: Pressure
    public let systemCPU: Double?
    public let swapUsed: Int64?
    public let observations: [CareApp]
    public let workers: [WorkerGroup]
    public let workersIncomplete: Bool
    public let skipped: Int
    public let incomplete: Bool
    public let missingWrites: Int
    public let shortHistories: Int
    public let interrupted: Bool

    init(report: ProcessReport? = nil, expected: Int = 0, pressure: Pressure = .unknown,
         systemCPU: Double? = nil, swapUsed: Int64? = nil, firstIncomplete: Bool = false) {
        let apps = report?.apps ?? []
        let date = report?.date ?? .now
        self.date = date
        self.pressure = pressure
        workers = report?.workers ?? []
        workersIncomplete = report?.workersIncomplete == true
        self.systemCPU = systemCPU.flatMap { (0...1).contains($0) ? $0 : nil }
        self.swapUsed = swapUsed.flatMap { $0 >= 0 ? $0 : nil }
        skipped = max(0, expected - apps.filter { $0.cpu != nil && $0.residentBytes != nil }.count)
        incomplete = firstIncomplete || report?.incomplete == true
        missingWrites = apps.filter { $0.writtenBytes == nil }.count
        shortHistories = apps.filter { date.timeIntervalSince($0.history.first?.date ?? date) < 60 }.count
        interrupted = report?.interruptedAt.map { date.timeIntervalSince($0) < 60 } ?? false
        observations = apps.compactMap(CareApp.review).sorted {
            if $0.needsReview != $1.needsReview { return $0.needsReview }
            if pressure.elevated, $0.sustainedMemory != $1.sustainedMemory { return $0.sustainedMemory }
            if $0.sustainedCPU != $1.sustainedCPU { return $0.sustainedCPU }
            if $0.residentBytes != $1.residentBytes { return $0.residentBytes > $1.residentBytes }
            return $0.id < $1.id
        }
    }

    static func sample(_ visibleApps: @MainActor @Sendable () -> ProcessReport.Applications,
                       context: @MainActor @Sendable () -> Context) async throws -> Self {
        try Task.checkCancellation()
        let visible = await visibleApps()
        let source = await context()
        guard !visible.isEmpty || source.report != nil else {
            return Self(pressure: source.pressure, systemCPU: source.systemCPU, swapUsed: source.swapUsed)
        }
        try Task.checkCancellation()
        // Seed the existing one-second check at scan time, including for retries and scheduled scans.
        // ProcessReport resets on sampling gaps, PID reuse and name changes.
        let first = ProcessReport.read(apps: visible, previous: source.report)
        try await Task.sleep(for: .seconds(1))
        let current = await visibleApps()
        try Task.checkCancellation()
        let report = ProcessReport.read(apps: current, previous: first)
        return Self(report: report, expected: current.count, pressure: source.pressure,
                    systemCPU: source.systemCPU, swapUsed: source.swapUsed, firstIncomplete: first.incomplete)
    }
}

public struct CareApp: Identifiable, Sendable {
    public let id: pid_t
    public let name: String
    public let residentBytes: Int64
    public let cpu: Double?
    public let cpuDuration: TimeInterval?
    public let memoryDuration: TimeInterval?
    public let historyDuration: TimeInterval
    public let sustainedCPU: Bool
    public let sustainedMemory: Bool
    public let writes: WriteActivity?
    private let main: AppUsage

    public var needsReview: Bool { sustainedCPU || sustainedMemory || writes?.repeated == true }

    public struct WriteActivity: Sendable {
        public let intervals: Int
        public let bytes: Int64
        public let duration: TimeInterval
        public var repeated: Bool { intervals >= 3 && duration >= 10 }
    }

    /// Only comparable, observed intervals qualify. One large transfer is not repeated activity.
    static func activity(_ history: [ProcessLoad.Reading], at date: Date) -> WriteActivity? {
        let window = history.filter { date.timeIntervalSince($0.date) <= 60 }
        let high = zip(window, window.dropFirst()).filter { _, reading in
            (reading.writesPerSecond ?? 0) >= 10 * 1_024 * 1_024
        }
        guard let first = high.first, let last = high.last,
              date.timeIntervalSince(last.1.date) <= ProcessReport.maximumGap,
              let bytes = CleanupOutcome.total(high.map { $0.1.writtenBytes }) else { return nil }
        return WriteActivity(intervals: high.count, bytes: bytes, duration: last.1.date.timeIntervalSince(first.0.date))
    }

    static func review(_ app: ProcessLoad) -> Self? {
        guard let memory = app.residentBytes, let date = app.history.last?.date else { return nil }
        let writes = activity(app.history, at: date)
        guard app.busySince != nil || app.largeSince != nil || writes != nil else { return nil }
        return Self(id: app.id, name: app.name, residentBytes: memory, cpu: app.cpu,
                    cpuDuration: app.busySince.map { date.timeIntervalSince($0) },
                    memoryDuration: app.largeSince.map { date.timeIntervalSince($0) },
                    historyDuration: date.timeIntervalSince(app.history.first?.date ?? date),
                    sustainedCPU: app.sustained, sustainedMemory: app.sustainedMemory, writes: writes, main: app.main)
    }

    /// A stale report or a replacement with the same PID must never receive this review.
    public func live(in report: ProcessReport?, at date: Date = .now) -> ProcessLoad? {
        guard let report, (0...ProcessReport.maximumGap).contains(date.timeIntervalSince(report.date)) else { return nil }
        return report.apps.first { $0.name == name && $0.main.sameProcess(as: main) }
    }
}
