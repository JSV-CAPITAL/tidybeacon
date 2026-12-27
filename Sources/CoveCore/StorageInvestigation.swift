import Darwin
import Foundation

/// One-time measurements never enable tracking or authorize a cleanup.
public struct StorageInvestigation: Sendable {
    public struct Item: Identifiable, Sendable {
        public var id: TrackedFolder { reading.folder }
        public let reading: StorageTrend.Measurement
        public let previous: StorageTrend.Measurement?
        public let reviewBytes: Int64?
    }

    public let items: [Item]
    public let unavailable: [TrackedFolder]
    public let date: Date

    public init(home: URL, ignoring rules: IgnoreList, watching: Set<TrackedFolder>, history: StorageTrend,
                since start: Date, progress: @Sendable (TrackedFolder) -> Void = { _ in }) throws {
        var items = [Item]()
        var missing = [TrackedFolder]()
        let extra = watching.subtracting(TrackedFolder.presets).sorted { $0.rawValue < $1.rawValue }
        for folder in TrackedFolder.presets + extra {
            try Task.checkCancellation()
            let url = folder.location(in: home)
            if rules.overlaps(url) { continue }
            if metadata(url) == nil && errno == ENOENT {
                if watching.contains(folder) { missing.append(folder) }
                continue
            }
            progress(folder)
            guard let reading = try? folder.measure(home: home, ignoring: rules) else {
                missing.append(folder)
                continue
            }
            let prior = history.measurements.first {
                $0.folder == folder && $0.date >= start && $0.date < reading.date && $0.sameFolder(as: reading)
            }
            let review = try? Self.reviewSize(folder, home: home, rules: rules)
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
    private static func reviewSize(_ folder: TrackedFolder, home: URL, rules: IgnoreList) throws -> Int64? {
        switch folder {
        case .downloads:
            var scanner = Scanner(home: home)
            scanner.ignored = rules
            var report = Report(scope: .cleanup, home: home)
            let files = try scanner.walk(scanner.downloadsRoot, kind: .installers, report: &report) { _, _ in }
            guard report.skipped == 0 else { return nil }
            return files.reduce(0) { $0 + $1.allocated }
        case .xcode:
            let scan = try XcodeStorage(home: home).scan(ignoring: rules)
            guard scan.skipped == 0 else { return nil }
            return scan.items.reduce(0) { $0 + ($1.bytes ?? 0) }
        default: return nil
        }
    }
}
