import Foundation

public struct LibraryScan: Sendable {
    public let id: UUID
    public let batch: PhotoLibrary.Batch
    public let coverage: PhotoCoverage
    public let unsupported, unavailable, lowDetail, batchNumber, stale, droppedSelections: Int
    private let index: PhotoIndex
    public private(set) var page: PhotoPage
    public var examined: Int { batch.positions.upperBound }
    public var skipped: Int { unsupported + unavailable + lowDetail }
    public var limited: Bool { batch.limited }

    private static func recheck(_ limited: Bool) -> PhotoIndex.Recheck {
        { items in try PhotoLibrary.changed(items, limited: limited) { _ in } }
    }

    public func filtered(_ filter: PhotoFilter, number: Int, selected: Set<String>) async throws -> Self {
        var result = self
        result.page = try await index.page(id: id, filter: filter, number: number, selected: selected)
        let visible = result.page.groups.flatMap { $0.compactMap(\.asset) }
        guard try Self.recheck(limited)(visible).isEmpty, try PhotoLibrary.limitedAccess() == limited
        else { throw PhotoLibrary.Problem.changed }
        return result
    }

    public func review(selected: Set<String>) async throws -> PhotoPage {
        try await index.review(id: id, selected: selected, recheck: Self.recheck(limited))
    }

    public func delete(selected: Set<String>) async throws {
        let confirmed = try await review(selected: selected)
        try await PhotoLibrary.delete(groups: confirmed.groups.map { $0.compactMap(\.asset) }, selected: selected,
                                      originals: confirmed.originals, limited: limited)
    }

    public static func scan(dates: Range<Date>? = nil, continuing previous: LibraryScan? = nil,
                            selected: Set<String> = [], originalsOnly: Bool = false,
                            progress: @Sendable (String, Int) -> Void) async throws -> (scan: Self, selected: Set<String>) {
        progress("Waiting for Photos access", 0)
        let limited = try await PhotoLibrary.requestAccess()
        try Task.checkCancellation()
        let batch: PhotoLibrary.Batch
        let batchNumber = (previous?.batchNumber ?? 0) + (originalsOnly ? 0 : 1)
        let index: PhotoIndex
        if let previous {
            guard previous.limited == limited else { throw PhotoLibrary.Problem.access }
            guard let next = originalsOnly ? previous.batch : previous.batch.next else { throw PhotoLibrary.Problem.changed }
            batch = next
            index = previous.index
        } else {
            guard !originalsOnly, selected.isEmpty else { throw PhotoLibrary.Problem.selection }
            batch = PhotoLibrary.Batch.first(dates: dates, limited: limited)
            index = try PhotoIndex()
        }
        let source: PhotoIndex.Source = { visit, progress in
            try PhotoLibrary.scan(batch, visit: visit, progress: { checked, total in
                if checked <= 1 || checked.isMultiple(of: 80) || checked == total {
                    progress("Comparing Apple Photos · \(total.formatted()) images", checked)
                }
            })
        }
        let result = try await index.advance(after: previous?.id, batch: batchNumber, source: originalsOnly ? nil : source,
                                             filter: previous?.page.filter ?? .init(), number: previous?.page.number ?? 0,
                                             selected: selected, recheck: recheck(limited), read: PhotoLibrary.original,
                                             progress: progress)
        try Task.checkCancellation()
        guard try PhotoLibrary.limitedAccess() == limited else { throw PhotoLibrary.Problem.access }
        let scan = Self(id: result.id, batch: batch, coverage: result.coverage,
                        unsupported: result.unsupported + (previous?.unsupported ?? 0),
                        unavailable: result.unavailable + (previous?.unavailable ?? 0),
                        lowDetail: result.lowDetail + (previous?.lowDetail ?? 0), batchNumber: batchNumber,
                        stale: result.stale + (previous?.stale ?? 0), droppedSelections: selected.count - result.selected.count,
                        index: index, page: result.page)
        return (scan, result.selected)
    }
}
