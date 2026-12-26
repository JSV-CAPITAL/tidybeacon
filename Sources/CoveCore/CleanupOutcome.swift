/// One completed operation. Allocation is counted only for confirmed successes.
public struct CleanupOutcome {
    public let kind: ActivityRecord.Kind
    public let completed: Int
    public let failed: Int
    public let skipped: Int
    public let amount: Int64?
    public let freeSpaceChange: Int64?

    public init?(_ records: [ActivityRecord], skipped: Int = 0,
                 before: StorageTrend.Point? = nil, after: StorageTrend.Point? = nil) {
        guard skipped >= 0, let kind = records.first?.kind ?? (skipped > 0 ? .trash : nil),
              [.trash, .restore, .cloud, .docker, .upgrade].contains(kind),
              records.allSatisfy({ $0.kind == kind }) else { return nil }
        let omitted = records.lazy.filter { $0.updateSkip != nil }.count
        guard skipped <= Int.max - omitted else { return nil }
        self.skipped = skipped + omitted
        let sizes = records.lazy.filter { !$0.failed && $0.updateSkip == nil }.map(\.bytes)
        self.kind = kind
        completed = sizes.count
        failed = records.count - completed - omitted
        amount = Self.total(sizes)
        if kind != .upgrade, let before, let after, before.total == after.total, after.date >= before.date {
            freeSpaceChange = after.free - before.free
        } else {
            freeSpaceChange = nil
        }
    }

    public static func total(_ sizes: some Sequence<Int64?>) -> Int64? {
        var sum: Int64?
        for size in sizes {
            let previous = sum ?? 0
            guard let size, size >= 0, size <= Int64.max - previous else { return nil }
            sum = previous + size
        }
        return sum
    }
}
