public extension SmartReport {
    // Standalone reviews may share files. Only suggestions have disjoint totals.
    var suggestedBytes: Int64 { suggestions.reduce(0) { $0 + $1.bytes } }
    var suggestedFileCount: Int { suggestions.reduce(0) { $0 + $1.files.count } }
    var isPartial: Bool {
        cleanup.skipped > 0 || xcodeSkipped > 0 || (!coverage.isEmpty && files == nil) ||
            (files?.skipped ?? 0) > 0 || comparisonSkipped > 0 || imageComparisonSkipped > 0
    }

    // Comparisons inherit the same folder inventory. Only count their additional skips here.
    var comparisonSkipped: Int {
        max(0, (duplicates?.skipped ?? 0) - (files?.skipped ?? 0))
    }

    var imageComparisonSkipped: Int {
        max(0, (similar?.skipped ?? 0) - (files?.skipped ?? 0))
    }
}
