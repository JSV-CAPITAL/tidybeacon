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
        let items = (1...5).map { Item(id: String($0), name: "same", width: 32, height: 32) }
        let data = ["1": Data([1]), "2": Data([2]), "3": Data([1]), "4": Data([2]), "5": Data([3])]
        let matches = try await PhotoOriginals.compare([items]) { data[$0.id] }
        XCTAssertEqual(matches.count, 2)
        XCTAssertEqual(matches.checked, 5)
        XCTAssertEqual(matches.matchedImages, 4)
        XCTAssertNil(matches.number("5"))
        XCTAssertTrue(matches.mustKeep("1", selected: ["3"]))
        XCTAssertFalse(matches.mustKeep("2", selected: ["3"]))

        let context = try XCTUnwrap(CGContext(data: nil, width: 32, height: 32, bitsPerComponent: 8,
            bytesPerRow: 32, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue))
        let sample = try XCTUnwrap(context.makeImage())
        let quality = PhotoQuality(sample, width: 32, height: 32, screenshot: false)
        let group = items.map { PhotoCandidate(asset: $0, quality: quality) }
        XCTAssertEqual(matches.label(group), "Similar previews with exact sets")
        XCTAssertEqual(matches.label([group[0], group[2]]), "Exact originals")
        XCTAssertEqual(matches.safeExtras(Array(group.prefix(4))).compactMap { $0.asset?.id }, ["3", "4"])
        try await matches.verify(items, selected: ["3", "4"]) { data[$0.id] }
        do {
            try await matches.verify(items, selected: ["1", "3"]) { data[$0.id] }
            XCTFail("Every verified set must retain an original")
        } catch PhotoLibrary.Problem.selection {}
        for changed in [Set(["1"]), ["3"], ["1", "3"]] {
            do {
                try await matches.verify(items, selected: ["3"]) { changed.contains($0.id) ? Data([9]) : data[$0.id] }
                XCTFail("A changed original cannot use the old review")
            } catch PhotoLibrary.Problem.changed {}
        }
        do {
            try await matches.verify(items, selected: ["3"]) { _ in nil }
            XCTFail("Losing local access must not downgrade exact matches to similar")
        } catch PhotoLibrary.Problem.changed {}
    }

    @MainActor func testUnavailableProtectedAndOverBudgetNeverBecomeExact() async throws {
        let first = Item(id: "a", name: "a", width: 10, height: 10)
        let second = Item(id: "b", name: "b", width: 10, height: 10)
        let favorite = Item(id: "c", name: "c", width: 10, height: 10, protection: "Favorite")
        let big = Item(id: "d", name: "d", width: 10, height: 10, bytes: Int64(PhotoOriginals.maxBytes) + 1)
        let results = try await PhotoOriginals.compare([[favorite, big, first, second]]) { item in
            XCTAssertTrue(["a", "b"].contains(item.id))
            return item.id == "a" ? Data() : nil
        }
        XCTAssertEqual(results.count, 0)
        XCTAssertEqual(results.protected, 1)
        XCTAssertEqual(results.unavailable, 3)
        let capped = try await PhotoOriginals.compare([[first, second]], maxReads: 2) { _ in Data([8]) }
        XCTAssertEqual(capped.count, 0)
        XCTAssertEqual(capped.capped, 1)
        let exhausted = try await PhotoOriginals.compare([[first, second]], budget: 0) { _ in
            XCTFail("Over budget")
            return nil
        }
        XCTAssertEqual(exhausted.capped, 2)
    }
}
