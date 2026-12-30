import Foundation

public struct LibraryScan: Sendable {
    public let id: UUID
    public let batch: PhotoLibrary.Batch
    public let coverage: PhotoCoverage
    public let unsupported, unavailable, lowDetail, batchNumber, stale: Int
    public private(set) var droppedSelections: Int
    private let index: PhotoIndex
    private let session: UUID
    private let excluded: Set<Data>
    public var submitted: Int { excluded.count }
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

    public func saveDraft(using scanner: Scanner, selected: Set<String>, replacing draft: PhotoDraft?) async throws {
        let marks = try await index.marks(id: id, selected: selected, recheck: Self.recheck(limited))
        let record = PhotoDraft.Record(session: session, saved: .now, dates: batch.dates, examined: examined,
                                       checked: coverage.checked, filter: page.filter, page: page.number,
                                       marks: marks, excluded: excluded.union(draft?.record.excluded ?? []))
        _ = try scanner.writePhotoDraft(record, replacing: draft)
    }

    /// Restore from a fresh fetch, never a saved numeric offset. Rebuild comparisons
    /// in bounded batches so changes to permissions and asset order are respected.
    public static func resume(_ draft: PhotoDraft, using scanner: Scanner,
                              progress: @Sendable (String, Int) -> Void) async throws -> (scan: Self, selected: Set<String>) {
        guard try scanner.readPhotoDraft()?.stamp == draft.stamp else { throw SupportFile.Failure.stale }
        var result = try await scan(dates: draft.record.dates, restoring: draft, progress: progress).scan
        while result.examined < draft.examined && result.batch.next != nil {
            result = try await scan(continuing: result, progress: progress).scan
        }
        while result.coverage.checked < draft.record.checked && result.coverage.pending > 0 {
            let before = result.coverage
            result = try await scan(continuing: result, originalsOnly: true, progress: progress).scan
            if result.coverage.pending >= before.pending { break }
        }
        let selected = try await result.index.restored(id: result.id, marks: draft.record.marks, recheck: recheck(result.limited))
        result = try await result.filtered(draft.record.filter, number: draft.record.page, selected: selected)
        result.droppedSelections = draft.count - selected.count
        guard try scanner.readPhotoDraft()?.stamp == draft.stamp else { throw SupportFile.Failure.stale }
        return (result, selected)
    }

    public func delete(selected: Set<String>, using scanner: Scanner) async throws {
        let confirmed = try await review(selected: selected)
        try await PhotoLibrary.delete(groups: confirmed.groups.map { $0.compactMap(\.asset) }, selected: selected,
                                      originals: confirmed.originals, limited: limited) {
            try scanner.excludeSubmittedPhotos(selected, session: session, filter: page.filter, page: page.number,
                                               examined: examined, checked: coverage.checked)
        }
    }

    public func continuing(afterRemoval removed: Set<String>) async throws -> Self {
        let result = try await index.continuing(id: id, removed: removed, filter: page.filter, number: page.number,
                                                recheck: Self.recheck(limited)) { PhotoLibrary.preview($0, maxPixelSize: 128) }
        guard try PhotoLibrary.limitedAccess() == limited else { throw PhotoLibrary.Problem.access }
        return Self(id: result.id, batch: batch, coverage: result.coverage, unsupported: unsupported,
                    unavailable: unavailable, lowDetail: lowDetail, batchNumber: batchNumber, stale: stale + result.stale,
                    droppedSelections: 0, index: index, session: session,
                    excluded: excluded.union(removed.map(PhotoDraft.key)), page: result.page)
    }

    public static func scan(dates: Range<Date>? = nil, continuing previous: LibraryScan? = nil,
                            selected: Set<String> = [], originalsOnly: Bool = false, restoring draft: PhotoDraft? = nil,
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
        let excluded = previous?.excluded ?? draft?.record.excluded ?? []
        let source: PhotoIndex.Source = { visit, progress in
            try PhotoLibrary.scan(batch, excluding: excluded, visit: visit, progress: { checked, total in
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
                        index: index, session: previous?.session ?? draft?.id ?? UUID(), excluded: excluded, page: result.page)
        return (scan, result.selected)
    }
}
