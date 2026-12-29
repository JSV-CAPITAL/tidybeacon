import CoreGraphics
import Foundation
import XCTest
@testable import CoveCore

final class PhotoOriginalsTests: XCTestCase {
    private typealias Item = PhotoLibrary.Item

    func testPagesKeepEqualAndMissingDatesAcrossBothBoundaries() {
        let date = Date(timeIntervalSinceReferenceDate: 100)
        let snapshot = (0..<20_003).map { (id: $0, date: $0 < 15_000 ? date : nil) }
        var ids = [Int]()
        while ids.count < snapshot.count {
            let page = PhotoLibrary.Batch.positions(start: ids.count, count: snapshot.count)
            XCTAssertEqual(page.count, min(10_000, snapshot.count - ids.count))
            ids += snapshot[page].map(\.id)
        }
        XCTAssertEqual(ids, Array(snapshot.indices))
        XCTAssertTrue(PhotoLibrary.Batch.positions(start: ids.count, count: snapshot.count).isEmpty)
        XCTAssertTrue(PhotoLibrary.Batch.positions(start: 0, count: 0).isEmpty)
    }

    private func source(_ items: [Item]) throws -> PhotoIndex.Source {
        let context = try XCTUnwrap(CGContext(data: nil, width: 32, height: 32, bitsPerComponent: 8,
            bytesPerRow: 32, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue))
        context.setFillColor(gray: 0, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 32, height: 32))
        context.setFillColor(gray: 1, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 16, height: 32))
        let preview = try XCTUnwrap(context.makeImage())
        return { visit, _ in
            for item in items { try visit(item, preview) }
            return (0, 0)
        }
    }

    private func item(_ id: String, screen: Bool = false, protected: String? = nil) -> Item {
        Item(id: id, name: id, width: 32, height: 32, isScreenshot: screen, protection: protected)
    }

    @MainActor func testCrossBatchGroupsKeepVerifiedSetsAndDistinguishUncheckedOriginals() async throws {
        let index = try PhotoIndex()
        let first = try await index.advance(after: nil, batch: 1, source: source([item("10000")]),
            recheck: { _ in [] }, read: { _ in XCTFail("No matching previews yet"); return nil })
        let protected = ["Favorite", "Edited", "Live Photo"]
        let second = [item("10001"), item("different"), item("cloud"), item("screen", screen: true)]
            + protected.map { item($0, protected: $0) }
        let next = try await index.advance(after: first.id, batch: 2, source: source(second),
            recheck: { _ in [] }, read: { item in
                XCTAssertNil(item.protection)
                if item.id == "cloud" { return nil }
                return item.id == "different" ? Data([2]) : Data([1])
            })
        let group = try XCTUnwrap(next.page.groups.first)
        let originals = next.page.originals
        XCTAssertEqual(group.count, 7)
        XCTAssertEqual(group.first?.batchNumber, 1)
        XCTAssertEqual(group.last?.batchNumber, 2)
        XCTAssertEqual(next.coverage.exactSets, 1)
        XCTAssertEqual(next.coverage.checked, 3)
        XCTAssertEqual(next.coverage.unchecked, 4)
        XCTAssertTrue(originals.description(for: "10001").contains("Exact set"))
        XCTAssertTrue(originals.description(for: "different").contains("Similar preview"))
        XCTAssertTrue(originals.description(for: "cloud").contains("unchecked"))
        XCTAssertTrue(originals.mustKeep("10000", selected: ["10001"]))
        XCTAssertEqual(originals.safeExtras(group).compactMap { $0.asset?.id }, ["10001", "different"])
        for id in protected + ["cloud"] {
            do {
                _ = try await index.review(id: next.id, selected: [id], recheck: { _ in [] })
                XCTFail("Never remove protected or unchecked originals")
            } catch PhotoLibrary.Problem.changed {}
        }
        let updated = try await index.advance(after: next.id, batch: 3, source: source([item("20001"), item("s", screen: true)]),
            selected: ["10001"], recheck: { _ in [] }, read: {
                XCTAssertTrue(["10000", "20001", "screen", "s"].contains($0.id))
                return Data([1])
            })
        XCTAssertEqual(updated.selected, ["10001"])
        XCTAssertEqual(updated.coverage.checked, 6)
        XCTAssertEqual(updated.coverage.exactImages, 5)
        XCTAssertTrue(updated.page.originals.mustKeep("10000", selected: ["10001", "20001"]))
        let changed = try await index.advance(after: updated.id, batch: 3, source: nil, selected: ["s", "10001"],
            recheck: { _ in ["10000"] }, read: { _ in XCTFail("Released assets must not be read"); return nil })
        XCTAssertEqual(changed.stale, 8)
        XCTAssertEqual(changed.selected, ["s"])
        XCTAssertEqual(changed.coverage.checked, 2)
    }

    @MainActor func testCrossBatchVerificationRejectsStaleKeepersAndRollsBackUnpublishedWork() async throws {
        let index = try PhotoIndex()
        let first = try await index.advance(after: nil, batch: 1, source: source([item("1"), item("2")]),
            recheck: { _ in [] }, read: { _ in Data([1]) })
        do {
            _ = try await index.advance(after: first.id, batch: 2, source: source([item("3")]),
                recheck: { _ in [] }, read: { $0.id == "3" ? Data([1]) : Data([2]) })
            XCTFail("A changed representative must not certify a new match")
        } catch PhotoLibrary.Problem.changed {}
        let limit = try await index.advance(after: first.id, batch: 2, source: source([item("3")]),
            pass: .init(reads: 1), recheck: { _ in [] }, read: { _ in Data([1]) })
        XCTAssertEqual(limit.coverage.exactImages, 2)
        XCTAssertEqual(limit.coverage.pending, 1)
        XCTAssertTrue(limit.page.originals.description(for: "3").contains("unchecked"))
        XCTAssertNil(limit.page.originals.number("3"))
        XCTAssertTrue(limit.page.originals.mustKeep("1", selected: ["2"]))
        // Ignore the completed update, like cancellation immediately before main-thread delivery.
        let page = try await index.page(id: first.id, filter: .init(), number: 0, selected: [])
        XCTAssertEqual(page.matches, ["1", "2"])
        do {
            _ = try await index.review(id: limit.id, selected: ["2"], recheck: { _ in [] })
            XCTFail("A discarded revision must not be reviewed")
        } catch PhotoLibrary.Problem.changed {}
        do {
            _ = try await index.review(id: first.id, selected: ["2"], recheck: { _ in ["1"] })
            XCTFail("Keepers must still be available before confirmation")
        } catch PhotoLibrary.Problem.changed {}
    }

    func testInclusiveLocalDatesHandleDaylightSavingAndInvalidRange() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "America/Los_Angeles"))
        let noon = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 3, day: 8, hour: 12)))
        let one = try XCTUnwrap(PhotoLibrary.dateRange(from: noon, through: noon, calendar: calendar))
        XCTAssertEqual(one.upperBound.timeIntervalSince(one.lowerBound), 23 * 3600)
        XCTAssertTrue(one.contains(one.lowerBound))
        XCTAssertFalse(one.contains(one.upperBound))
        XCTAssertNil(PhotoLibrary.dateRange(from: one.upperBound, through: noon, calendar: calendar))
    }

    @MainActor func testMixedPreviewsKeepOneOriginalInEachSetAndReverifyBothSides() async throws {
        let items = (1...5).map { item(String($0)) }
        let data = ["1": Data([1]), "2": Data([2]), "3": Data([1]), "4": Data([2]), "5": Data([3])]
        let index = try PhotoIndex()
        let result = try await index.advance(after: nil, batch: 1, source: source(items),
            recheck: { _ in [] }, read: { data[$0.id] })
        let matches = result.page.originals
        XCTAssertEqual(result.coverage.exactSets, 2)
        XCTAssertEqual(result.coverage.checked, 5)
        XCTAssertEqual(result.coverage.exactImages, 4)
        XCTAssertNil(matches.number("5"))
        XCTAssertTrue(matches.mustKeep("1", selected: ["3"]))
        XCTAssertFalse(matches.mustKeep("2", selected: ["3"]))
        let group = try XCTUnwrap(result.page.groups.first)
        XCTAssertEqual(matches.label(group), "Similar previews with exact sets")
        XCTAssertEqual(matches.label([group[0], group[2]]), "Exact originals")
        XCTAssertEqual(matches.safeExtras(Array(group.prefix(4))).compactMap { $0.asset?.id }, ["3", "4"])
        try await matches.verify(items, selected: ["3", "4"]) { data[$0.id] }
        do {
            _ = try await index.review(id: result.id, selected: ["1", "3"], recheck: { _ in [] })
            XCTFail("Every verified set must retain an original")
        } catch PhotoLibrary.Problem.selection {}
        for changed in [Set(["1"]), ["3"], ["1", "3"], ["5"]] {
            do {
                try await matches.verify(items, selected: ["3", "5"]) { changed.contains($0.id) ? Data([9]) : data[$0.id] }
                XCTFail("A changed original cannot use the old review")
            } catch PhotoLibrary.Problem.changed {}
        }
        do {
            try await matches.verify(items, selected: ["3"]) { _ in nil }
            XCTFail("Losing local access must not downgrade exact matches to similar")
        } catch PhotoLibrary.Problem.changed {}
    }

    @MainActor func testUnavailableProtectedAndOverBudgetResumeWithFairRetries() async throws {
        let items = [item("a"), item("b"), item("favorite", protected: "Favorite"),
                     Item(id: "d", name: "d", width: 10, height: 10, bytes: Int64(PhotoOriginals.maxBytes) + 1)]
        let index = try PhotoIndex()
        let empty = try await index.advance(after: nil, batch: 1, source: source(items), pass: .init(remaining: 0),
            recheck: { _ in [] }, read: { _ in XCTFail("Over budget"); return nil })
        XCTAssertEqual(empty.coverage.pending, 2)
        XCTAssertEqual(empty.coverage.protected, 1)
        XCTAssertEqual(empty.coverage.oversized, 1)
        let missing = try await index.advance(after: empty.id, batch: 1, source: nil,
            recheck: { _ in [] }, read: { item in
                XCTAssertTrue(["a", "b"].contains(item.id))
                return item.id == "a" ? Data() : nil
            })
        XCTAssertEqual(missing.coverage.unavailable, 2)
        let retry = try await index.advance(after: missing.id, batch: 1, source: nil, pass: .init(reads: 1),
            recheck: { _ in [] }, read: { XCTAssertEqual($0.id, "a"); return nil })
        let next = try await index.advance(after: retry.id, batch: 1, source: nil, pass: .init(reads: 1),
            recheck: { _ in [] }, read: { XCTAssertEqual($0.id, "b"); return Data([8]) })
        XCTAssertEqual(next.coverage.checked, 1)
        let finished = try await index.advance(after: next.id, batch: 1, source: nil, selected: ["a", "b"],
            recheck: { _ in [] }, read: { _ in Data([8]) })
        XCTAssertEqual(finished.selected, ["b"], "A successful retry must not select a newly eligible original")
        XCTAssertEqual(finished.coverage.exactImages, 2)
        XCTAssertEqual(finished.coverage.unavailable, 0)
    }

    @MainActor func testDateSizeConfidenceAndScreenshotFiltersPreserveKeeperContext() async throws {
        let date = Date(timeIntervalSinceReferenceDate: 1_000)
        let items = [item("1"), Item(id: "2", name: "second", width: 32, height: 32, created: date),
                     item("3"), item("4"), item("5", screen: true), item("6", screen: true)]
        let index = try PhotoIndex()
        let result = try await index.advance(after: nil, batch: 1, source: source(items), recheck: { _ in [] },
            read: { item in
                if item.id == "4" { return nil }
                return ["1", "2"].contains(item.id) ? Data(repeating: 1, count: 1_048_576) : Data([3])
            })
        var filter = PhotoFilter()
        filter.dates = date..<date.addingTimeInterval(10)
        filter.minimumMiB = 1
        filter.confidence = .exact
        let page = try await index.page(id: result.id, filter: filter, number: 8, selected: ["2"])
        XCTAssertEqual(page.number, 0)
        XCTAssertEqual(page.matches, ["2"])
        XCTAssertEqual(page.groups.first?.compactMap { $0.asset?.id }, ["1", "2"])
        XCTAssertTrue(page.originals.mustKeep("1", selected: ["2"]))
        filter = .init()
        filter.confidence = .similar
        let similar = try await index.page(id: result.id, filter: filter, number: 0, selected: ["2"])
        XCTAssertEqual(similar.matches, ["3"])
        filter.confidence = .unchecked
        let unchecked = try await index.page(id: result.id, filter: filter, number: 0, selected: ["2"])
        XCTAssertEqual(unchecked.matches, ["4"])
        filter = .init()
        filter.screenshots = true
        let screenshots = try await index.page(id: result.id, filter: filter, number: 0, selected: ["2"])
        XCTAssertEqual(screenshots.matches, ["5", "6"])
        let review = try await index.review(id: result.id, selected: ["2", "6"], recheck: { _ in [] })
        XCTAssertEqual(review.matches, ["2", "6"])
        XCTAssertEqual(review.groups.flatMap { $0.compactMap { $0.asset?.id } }, ["1", "2", "5", "6"])
    }

    @MainActor func testTemporaryIndexKeepsFirstBatchBeyondTwentyThousandWithoutLoadingWholeGroup() async throws {
        let index = try PhotoIndex()
        let first = try await index.advance(after: nil, batch: 1, source: source([item("first")]),
            recheck: { _ in [] }, read: { _ in nil })
        var result = first
        for batch in 2...3 {
            let photos = (0..<10_000).map { item("\(batch)-\($0)", screen: true) }
            result = try await index.advance(after: result.id, batch: batch, source: source(photos),
                pass: .init(remaining: 0), recheck: { items in
                    XCTAssertLessThanOrEqual(items.count, 128)
                    return []
                }, read: { _ in nil })
            XCTAssertLessThanOrEqual(result.page.groups.flatMap { $0 }.count, PhotoPage.size)
        }
        result = try await index.advance(after: result.id, batch: 4, source: source([item("last")]),
            pass: .init(remaining: 0), recheck: { _ in [] }, read: { _ in nil })
        XCTAssertEqual(result.coverage.images, 20_002)
        XCTAssertEqual(result.coverage.groups, 2)
        XCTAssertEqual(result.page.groups.first?.compactMap { $0.asset?.id }, ["first", "last"])
        let tail = try await index.page(id: result.id, filter: .init(), number: result.page.last, selected: [])
        XCTAssertEqual(tail.matches, ["3-9998", "3-9999"])
    }
}
