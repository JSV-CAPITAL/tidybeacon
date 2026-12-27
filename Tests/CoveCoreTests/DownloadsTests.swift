import Darwin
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

    func testDownloadAppGroupsRespectFiltersAndPicks() async throws {
        let home = try fixture()
        let first = try write(home, "order.pdf")
        let second = try write(home, "order.csv")
        let other = try write(home, "movie.mp4")
        let unknown = try write(home, "order.txt")
        let tag = Data("0083;672a01b3;Google Chrome;EE10E149-8E95-457C-A36C-58AE3F8C517D".utf8)
        for url in [first, second, other] {
            try tag.withUnsafeBytes {
                guard setxattr(url.path, "com.apple.quarantine", $0.baseAddress, $0.count, 0, XATTR_NOFOLLOW) == 0 else {
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }
            }
        }
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 100)], ofItemAtPath: second.path)
        let report = try CoveCore.Scanner(home: home).scan(.downloads)
        let sources = try await Downloads.sources(in: report)
        var query = FileQuery()
        query.filter = .all
        query.search = "order"
        query.order = .oldest
        let groups = await query.groupedByApp(in: report, sources: sources)
        let chrome = try XCTUnwrap(groups[.app("Google Chrome")])
        let insight = report.insight(for: try XCTUnwrap(chrome.files.first))
        XCTAssertTrue(insight.source.contains("Google Chrome"))
        XCTAssertTrue(insight.source.contains("unverified"))
        XCTAssertEqual(insight.advice, .keep)
        XCTAssertEqual(chrome.files.map(\.url), [second, first])
        XCTAssertEqual(chrome.total, chrome.files.reduce(0) { $0 + $1.allocated })
        XCTAssertEqual(groups[.unknown]?.files.map(\.url), [unknown])
        XCTAssertEqual(groups[.all]?.files.count, 3)
        var picks = [other: Int64(1)]
        chrome.setSelected(true, in: &picks)
        XCTAssertEqual(Set(picks.keys), [first, second, other])
        chrome.setSelected(false, in: &picks)
        XCTAssertEqual(Set(picks.keys), [other])
        query.filter = .old
        let filtered = await query.groupedByApp(in: report, sources: sources)
        XCTAssertEqual(filtered[.app("Google Chrome")]?.files.map(\.url), [second])
    }

    func testDownloadAppLabelsAreUntrustedAndBounded() {
        func source(_ tag: String) -> Downloads.Source { .reported(by: Array(tag.utf8)[...]) }
        XCTAssertEqual(source("0081;672a01b3;Safari;"), .app("Safari"))
        XCTAssertEqual(source("0081;672a01b3;邮件"), .app("邮件"))
        for raw in ["", "Safari", "invalid;0;Safari", "0081;time;Safari", "0081;0;Safari;1;extra"] {
            XCTAssertEqual(source(raw), .unknown)
        }
        for agent in ["", "All apps", "UNKNOWN APP", "https://example.com", "mail@example.com",
                      "Safari\nMail", "\u{202E}spoof", String(repeating: "x", count: 81)] {
            XCTAssertEqual(source("0081;672a01b3;\(agent);"), .unknown)
        }
    }

    func testChangedOrUnrelatedFileHasNoDownloadAttribution() async throws {
        let home = try fixture()
        let file = try write(home, "receipt.pdf")
        let scanner = CoveCore.Scanner(home: home)
        let downloads = try scanner.scan(.downloads)
        let generic = try scanner.scan(.files(file.deletingLastPathComponent()))
        let other = try await Downloads.sources(in: generic)
        XCTAssertTrue(other.isEmpty)
        try Data("changed".utf8).write(to: file)
        let sources = try await Downloads.sources(in: downloads)
        XCTAssertNil(sources[file])
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await Downloads.sources(in: downloads)
        }
        do { _ = try await task.value; XCTFail("Cancelled metadata read returned results") }
        catch is CancellationError {}
    }
}
