import Darwin
import Foundation

/// Only the target and original volume reading survive a relaunch. No actions are authorized.
public struct CleanupGoal: Codable, Sendable {
    public let amount: Int64
    public let start: StorageTrend.Point
    private let volume: UUID
    public var targetFree: Int64 { start.free + amount }

    public init?(amount: Int64, start: StorageTrend.Point?, volume: UUID?) {
        guard let start, let volume, start.total > 0, (0...start.total).contains(start.free),
              start.date.timeIntervalSince1970 > 0, start.date.timeIntervalSince1970.isFinite,
              amount > 0, amount <= start.total - start.free else { return nil }
        self.amount = amount
        self.start = start
        self.volume = volume
    }

    public static func load(_ data: Data?) -> Self? {
        guard let data, data.count <= 1024 else { return nil }
        return try? JSONDecoder().decode(Self.self, from: data)
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        guard let goal = try Self(amount: values.decode(Int64.self, forKey: .amount),
                                  start: values.decode(StorageTrend.Point.self, forKey: .start),
                                  volume: values.decode(UUID.self, forKey: .volume)) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        self = goal
    }

    public func remaining(at reading: StorageTrend.Point?, volume: UUID?) -> Int64? {
        guard volume == self.volume, let reading, reading.total == start.total,
              reading.date >= start.date, (0...reading.total).contains(reading.free) else { return nil }
        // New writes can increase the shortfall beyond the original goal.
        return max(0, targetFree - reading.free)
    }
}

public struct CleanupOptions: Sendable {
    public struct Option: Identifiable, Sendable {
        public let id: TrackedFolder
        public let bytes: Int64
        let stamp: Stamp

        public func current(home: URL, ignoring rules: IgnoreList) -> Bool {
            let url = id.location(in: home)
            return !rules.overlaps(url) && directoryInfo(url).map(Stamp.init) == stamp
        }
    }

    public let options: [Option]
    public let inTrash: HeldInTrash?
    public let skipped: Int

    public init(home: URL, goal: CleanupGoal, remaining: Int64, ignoring rules: IgnoreList,
                selected: Set<URL>, history: ActivityHistory?,
                isRunning: @Sendable (String) -> Bool, xcodeIsBusy: @Sendable () -> Bool) throws {
        var options = [Option]()
        var excluded = rules
        for url in selected { excluded.insert(url) }
        var skipped = 0
        let folders: [TrackedFolder] = [.chrome, .slack, .vscode, .codex, .cursor, .claude, .gemini, .xcode, .downloads]
        for folder in folders {
            try Task.checkCancellation()
            let root = folder.location(in: home)
            guard !excluded.overlaps(root) else { continue }
            if metadata(root) == nil && errno == ENOENT { continue }
            guard let info = directoryInfo(root), info.st_dev == directoryInfo(home)?.st_dev,
                  info.st_uid == getuid(), info.st_flags & UInt32(SF_DATALESS | UF_HIDDEN) == 0,
                  folder != .xcode || !xcodeIsBusy(),
                  let bytes = try? StorageInvestigation.reviewSize(folder, home: home, rules: rules, isRunning: isRunning),
                  directoryInfo(root).map(Stamp.init) == Stamp(info) else {
                skipped += 1
                continue
            }
            guard bytes > 0 else { continue }
            options.append(Option(id: folder, bytes: bytes, stamp: Stamp(info)))
            excluded.insert(root)
        }
        try Task.checkCancellation()
        self.skipped = skipped
        self.options = options.sorted { a, b in
            // Caches first. Prefer the smallest review that could close the gap.
            func priority(_ id: TrackedFolder) -> Int { id == .downloads ? 2 : id == .xcode ? 1 : 0 }
            if priority(a.id) != priority(b.id) { return priority(a.id) < priority(b.id) }
            if a.bytes == b.bytes { return a.id.rawValue < b.id.rawValue }
            if min(a.bytes, b.bytes) >= remaining { return a.bytes < b.bytes }
            return a.bytes > b.bytes
        }
        if let history {
            inTrash = try? TrashInventory(home: home, mounts: []).heldInTrash(
                since: goal.start.date, history: history, ignoring: rules)
        } else { inTrash = nil }
        try Task.checkCancellation()
    }
}
