/// One completed operation. Allocation is counted only for confirmed successes.
public struct CleanupOutcome {
    public let kind: ActivityRecord.Kind
    public let completed: Int
    public let failed: Int
    public let skipped: Int
    public let amount: Int64?

    public init?(_ records: [ActivityRecord], skipped: Int = 0) {
        guard skipped >= 0, let kind = records.first?.kind ?? (skipped > 0 ? .trash : nil),
              [.trash, .restore, .cloud, .docker].contains(kind),
              records.allSatisfy({ $0.kind == kind }) else { return nil }
        self.skipped = skipped
        let sizes = records.lazy.filter { !$0.failed }.map(\.bytes)
        self.kind = kind
        completed = sizes.count
        failed = records.count - completed
        amount = Self.total(sizes)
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
