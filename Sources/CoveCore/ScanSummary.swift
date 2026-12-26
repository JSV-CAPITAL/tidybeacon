public extension SmartReport {
    // Standalone reviews may share files. Only suggestions have disjoint totals.
    var suggestedBytes: Int64 { suggestions.reduce(0) { $0 + $1.bytes } }
    var suggestedFileCount: Int { suggestions.reduce(0) { $0 + $1.files.count } }
    var isPartial: Bool {
        cleanup.skipped > 0 || (downloads?.skipped ?? 1) > 0 || (duplicates?.skipped ?? 1) > 0 || xcodeSkipped > 0
    }

    // Duplicate detection reuses the Downloads inventory and inherits its skipped count.
    var comparisonSkipped: Int {
        max(0, (duplicates?.skipped ?? 0) - (downloads?.skipped ?? 0))
    }
}
