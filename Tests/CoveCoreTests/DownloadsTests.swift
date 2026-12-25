import Foundation
import XCTest
@testable import CoveCore

final class DownloadsTests: XCTestCase {
    @discardableResult
    private func write(_ home: URL, _ name: String) throws -> URL {
        let file = home.appending(path: "Downloads/" + name, directoryHint: .notDirectory)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(name.utf8).write(to: file)
        return file
    }

    func testTypesAndTotalsFollowSearchAndSort() async throws {
        let home = try fixture()
        for name in ["setup.DMG", "archive.tar.gz", "photo.HEIC", "movie.Mp4", "README"] {
            try write(home, name)
        }
        let recent = try write(home, "Invoices/receipt.PDF")
        let old = try write(home, "Invoices/order.xlsx")
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 100)], ofItemAtPath: old.path)
        let report = try CoveCore.Scanner(home: home).scan(.downloads)
        var query = FileQuery()
        query.filter = .all
        query.order = .oldest
        let groups = await query.grouped(in: report)
        XCTAssertEqual(Set(groups.keys), Set(Downloads.Category.allCases))
        XCTAssertEqual(groups[.all]?.files.count, 7)
        XCTAssertEqual(groups[.all]?.total, report.files.reduce(0) { $0 + $1.allocated })
        XCTAssertEqual(groups[.documents]?.files.map(\.url), [old, recent])
        query.search = "invoices/"
        query.filter = .old
        let filtered = await query.grouped(in: report)
        XCTAssertEqual(filtered[.all]?.files.map(\.url), [old])
        XCTAssertEqual(filtered[.documents]?.total, FileItem.capture(old)?.allocated)
        XCTAssertNil(filtered[.media])
    }

    func testPartialDownloadsAndSidecarsAreExcludedAndRechecked() throws {
        let home = try fixture()
        for name in ["app.pkg.CRDOWNLOAD", "video.mp4.part", "book.download/page.pdf",
                     "archive.zip", "archive.zip.aria2", "photo.tmp"] {
            try write(home, name)
        }
        let selected = try write(home, "keep.part.pdf")
        let report = try CoveCore.Scanner(home: home).scan(.downloads)
        XCTAssertEqual(report.files.map(\.url), [selected])
        let plan = try XCTUnwrap(TrashPlan(report: report, selection: [selected]))
        try write(home, "keep.part.pdf.aria2")
        XCTAssertNotNil(plan.execute { _ in XCTFail("New download marker") }.first?.failure)
    }

    func testNewPartialMarkerOnRetainedDuplicatePreventsMove() throws {
        let home = try fixture()
        let first = try write(home, "first.zip")
        let second = try write(home, "second.zip")
        try Data(contentsOf: first).write(to: second)
        let report = try CoveCore.Scanner(home: home).scan(.duplicates(first.deletingLastPathComponent()))
        let plan = try XCTUnwrap(TrashPlan(report: report, selection: [first]))
        try write(home, "second.zip.aria2")
        XCTAssertNotNil(plan.execute { _ in XCTFail("Retained download is incomplete") }.first?.failure)
    }

    func testOnlySelectedDownloadCanMove() throws {
        let home = try fixture()
        let receipt = try write(home, "receipt.pdf")
        try write(home, "photo.jpg")
        let report = try CoveCore.Scanner(home: home).scan(.downloads)
        let outside = home.appending(path: "receipt.pdf")
        XCTAssertNil(TrashPlan(report: report, selection: [receipt, outside]))
        let plan = try XCTUnwrap(TrashPlan(report: report, selection: [receipt]))
        var moved = [URL]()
        let results = plan.execute { moved.append($0) }
        XCTAssertEqual(moved, [receipt])
        XCTAssertNil(results.first?.failure)
    }
}
