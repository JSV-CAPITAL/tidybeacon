import Darwin
import Foundation

/// One-time measurements never enable tracking or authorize a cleanup.
public struct StorageInvestigation: Sendable {
    public struct Item: Identifiable, Sendable {
        public var id: TrackedFolder { reading.folder }
        public let reading: StorageTrend.Measurement
        public let previous: StorageTrend.Measurement?
        public let reviewBytes: Int64?
        public var growth: Int64? { previous.map { reading.bytes - $0.bytes } }
    }

    public let items: [Item]
    public let unavailable: [TrackedFolder]
    public let date: Date
    public let automatic: Bool

    /// Keep the size ranking for inspection. Prioritize actionable rows with measured growth for recovery.
    public var reviewOrder: [Item] {
        items.sorted { a, b in
            let left = a.reviewBytes ?? 0, right = b.reviewBytes ?? 0
            if (left > 0) != (right > 0) { return left > 0 }
            let aGrew = (a.growth ?? 0) > 0, bGrew = (b.growth ?? 0) > 0
            if aGrew != bGrew { return aGrew }
            return left > right
        }
    }

    public init(home: URL, ignoring rules: IgnoreList, watching: Set<TrackedFolder>, history: StorageTrend,
                since start: Date, automatic: Bool = false, includeResources: Bool = false,
                isRunning: @Sendable (String) -> Bool = { _ in true },
                progress: @Sendable (TrackedFolder) -> Void = { _ in }) throws {
        self.automatic = automatic
        var items = [Item]()
        var missing = [TrackedFolder]()
        let extra = watching.subtracting(TrackedFolder.presets).sorted { $0.rawValue < $1.rawValue }
        let folders = TrackedFolder.presets + extra
        for folder in folders where !automatic || watching.contains(folder) {
            try Task.checkCancellation()
            let url = folder.location(in: home)
            if rules.overlaps(url) { continue }
            if automatic {
                // An alert cannot authorize access to a newly selected or replaced folder.
                guard let last = history.measurements.last(where: { $0.folder == folder }),
                      let root = directoryInfo(url), TrashRecovery.sameObject(last.root, root) else {
                    missing.append(folder)
                    continue
                }
            }
            if metadata(url) == nil && errno == ENOENT {
                if watching.contains(folder) { missing.append(folder) }
                continue
            }
            progress(folder)
            guard let reading = try? folder.measure(home: home, ignoring: rules, includeResources: includeResources && watching.contains(folder)) else {
                missing.append(folder)
                continue
            }
            let prior = history.measurements.first {
                $0.folder == folder && $0.date >= start && $0.date < reading.date && $0.sameFolder(as: reading)
            }
            let review = try? Self.reviewSize(folder, home: home, rules: rules, isRunning: isRunning)
            guard let end = directoryInfo(url), Stamp(end) == reading.root else {
                missing.append(folder)
                continue
            }
            items.append(Item(reading: reading, previous: watching.contains(folder) ? prior : nil,
                              reviewBytes: review.flatMap { $0 <= reading.bytes ? $0 : nil }))
        }
        try Task.checkCancellation()
        self.items = items.sorted {
            $0.reading.bytes == $1.reading.bytes ? $0.id.rawValue < $1.id.rawValue : $0.reading.bytes > $1.reading.bytes
        }
        unavailable = missing
        date = .now
    }

    // Only quote candidates from the same eligibility checks used by the destination tool.
    static func reviewSize(_ folder: TrackedFolder, home: URL, rules: IgnoreList, now: @escaping @Sendable () -> Date = { .now },
                           isRunning: @Sendable (String) -> Bool) throws -> Int64? {
        let root = folder.location(in: home)
        guard !rules.overlaps(root) else { return nil }
        func sum(_ items: [ToolItem]) -> Int64? {
            guard !items.isEmpty else { return 0 }
            return CleanupOutcome.total(items.map(\.bytes))
        }
        switch folder {
        case .downloads:
            var scanner = Scanner(home: home)
            scanner.ignored = rules
            var report = Report(scope: .cleanup, home: home)
            let files = try scanner.walk(scanner.downloadsRoot, kind: .installers, report: &report) { _, _ in }
            guard report.skipped == 0 else { return nil }
            return files.isEmpty ? 0 : CleanupOutcome.total(files.map(\.allocated))
        case .xcode:
            let scan = try XcodeStorage(home: home).scan(ignoring: rules)
            guard scan.skipped == 0 else { return nil }
            return sum(scan.items)
        case .chrome:
            let scan = try BrowserStorage(home: home).scan(under: root, ignoring: rules, isRunning: isRunning)
            guard scan.skipped == 0, scan.running.isEmpty else { return nil }
            return sum(scan.items)
        case .lmStudio, .huggingFace:
            let scan = try AIStorage(home: home).scan(under: root, ignoring: rules, isRunning: isRunning)
            guard scan.skipped == 0, !scan.running else { return nil }
            return sum(scan.items)
        case .slack, .vscode:
            let storage = AdvancedStorage(home: home, now: now)
            let url = root.appending(path: "Cache_Data", directoryHint: .isDirectory)
            guard let cache = storage.desktopCache(at: url) else { return nil }
            return try storage.desktopCache(cache, isRunning: isRunning)?.bytes
        case .codex, .claude, .cursor, .gemini:
            let storage = AIStorage(home: home, now: now)
            let url = folder == .gemini ? root : root.appending(path: "Cache_Data", directoryHint: .isDirectory)
            guard let cache = storage.assistantCache(at: url), !cache.running(isRunning),
                  let item = try storage.inspectCache(cache), !cache.running(isRunning) else { return nil }
            return item.bytes
        default: return nil
        }
    }
}

/// One investigation per spike. An incomplete reading can retry twice, with increasing delays.
public struct StorageSpikeChecks: Sendable {
    private var lastAttempt: Date?
    private var attempts = 0
    private var complete = false
    private var wasRapid = false

    public init() {}

    public mutating func begin(spike: Bool, rapid: Bool = false, ready: Bool, now: Date = .now) -> Bool {
        // A new rapid loss can occur inside yesterday's open growth alert. Share the cooldown.
        if (!spike && !rapid) || (rapid && !wasRapid) {
            complete = false
            attempts = 0
        }
        wasRapid = rapid
        let delay: TimeInterval = attempts < 2 ? 900 : 3600
        guard spike || rapid, ready, !complete, attempts < 3,
              now.timeIntervalSince(lastAttempt ?? .distantPast) >= delay else { return false }
        lastAttempt = now
        attempts += 1
        return true
    }

    public mutating func finish(complete: Bool) { self.complete = complete }
}
