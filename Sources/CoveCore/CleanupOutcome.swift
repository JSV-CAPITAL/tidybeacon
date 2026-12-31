import Foundation

/// One completed operation. Allocation is counted only for confirmed successes.
public struct CleanupOutcome {
    public let kind: ActivityRecord.Kind
    public let completed: Int
    public let failed: Int
    public let skipped: Int
    public let amount: Int64?
    public struct CacheResult: Identifiable {
        public let id: String
        public let count: Int
        public let allocated: Int64?
    }
    public let appCaches: [CacheResult]
    public let freeSpaceChange: Int64?
    public let freeBefore: Int64?
    public let freeAfter: Int64?

    public init?(_ records: [ActivityRecord], skipped: Int = 0,
                 before: StorageTrend.Point? = nil, after: StorageTrend.Point? = nil, emptyKind: ActivityRecord.Kind = .trash) {
        guard skipped >= 0, let kind = records.first?.kind ?? (skipped > 0 ? emptyKind : nil),
              [.trash, .restore, .cloud, .docker, .upgrade, .permanent].contains(kind),
              records.allSatisfy({ $0.kind == kind }) else { return nil }
        let omitted = records.lazy.filter(\.skipped).count
        guard skipped <= Int.max - omitted else { return nil }
        self.skipped = skipped + omitted
        let sizes = records.lazy.filter { !$0.failed && $0.updateSkip == nil }.map(\.bytes)
        let caches = records.filter {
            $0.kind == .trash && !$0.failed && $0.recovery?.application != nil &&
            $0.recovery?.isAppBundle == false && $0.recovery?.ticket.support != nil
        }
        appCaches = Dictionary(grouping: caches, by: { $0.recovery?.application?.path ?? "" })
            .map { CacheResult(id: $0.key, count: $0.value.count, allocated: Self.total($0.value.map(\.bytes))) }
            .sorted { $0.id < $1.id }
        self.kind = kind
        completed = sizes.count
        failed = records.count - completed - omitted
        amount = Self.total(sizes)
        freeBefore = before?.free
        freeAfter = after?.free
        freeSpaceChange = kind == .upgrade ? nil : Self.change(before: before, after: after)
    }

    public static func remaining(total: Int, processed: Int, elapsed: TimeInterval) -> Int? {
        guard processed >= 2, processed < total, elapsed.isFinite, elapsed >= 2 else { return nil }
        let seconds = elapsed / Double(processed) * Double(total - processed)
        guard seconds < 86_400 else { return nil }
        return max(1, Int(seconds.rounded(.up)))
    }

    static func change(before: StorageTrend.Point?, after: StorageTrend.Point?) -> Int64? {
        guard let before, let after, before.total == after.total, after.date >= before.date else { return nil }
        return after.free - before.free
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
