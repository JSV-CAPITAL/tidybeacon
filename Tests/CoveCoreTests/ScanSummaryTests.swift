import Foundation
import XCTest
@testable import CoveCore

final class ScanSummaryTests: XCTestCase {
    func testSummaryMeasuresOnlySuggestedFilesAndFlagsUnavailableDownloads() throws {
        let home = try fixture()
        for name in ["Library/Caches", "Library/Logs", "Downloads"] {
            try FileManager.default.createDirectory(at: home.appending(path: name), withIntermediateDirectories: true)
        }
        let downloads = home.appending(path: "Downloads", directoryHint: .isDirectory)
        for name in ["first", "second", "third"] {
            try Data("Identical".utf8).write(to: downloads.appending(path: name))
        }
        var scanner = CoveCore.Scanner(home: home)
        let report = try scanner.smartScan()
        let selection = Set(report.suggestions.flatMap(\.files).map(\.url))
        let plan = try XCTUnwrap(TrashPlan(smart: report, selection: selection))
        XCTAssertFalse(report.isPartial)
        XCTAssertEqual(report.suggestedFileCount, 2)
        XCTAssertEqual(report.suggestedBytes, plan.bytes)

        scanner.ignored.insert(downloads)
        let excluded = try scanner.smartScan()
        XCTAssertTrue(excluded.isPartial)
        XCTAssertEqual(excluded.suggestedBytes, 0)
    }

    func testComparisonSkipsExcludeUnreadableDownloadsAlreadyReported() throws {
        let home = try fixture()
        var downloads = Report(scope: .files(home), home: home)
        downloads.skipped = 4
        var copies = Report(scope: .duplicates(home), home: home)
        copies.skipped = 5
        let report = SmartReport(suggestions: [], cleanup: Report(scope: .cleanup, home: home),
                                 coverage: [], files: downloads, downloads: downloads, duplicates: copies, similar: nil,
                                 xcode: [], xcodeSkipped: 0,
                                 date: .now, largeOrOld: (0, 0))
        XCTAssertTrue(report.isPartial)
        XCTAssertEqual(report.comparisonSkipped, 1)
    }
}
