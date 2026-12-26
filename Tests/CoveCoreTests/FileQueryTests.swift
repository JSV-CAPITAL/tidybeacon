import Foundation
import XCTest
@testable import CoveCore

final class FileQueryTests: XCTestCase {
    private func sample(_ root: URL, _ name: String) throws -> FileItem {
        let url = root.appending(path: name)
        try Data("Sample".utf8).write(to: url)
        return try XCTUnwrap(FileItem.capture(url))
    }

    func testCombinedLimitsUseDiskAllocationAndIndependentAgeBoundaries() throws {
        let small = try sample(fixture(), "document")
        var info = try XCTUnwrap(metadata(small.url))
        info.st_size = 900_000_000
        info.st_blocks = 100_000
        let file = try XCTUnwrap(FileItem(small.url, info: info))
        var filter = FileQuery.Filter.candidates
        let now = Date.now
        let cutoff = now.addingTimeInterval(-90 * 86_400)
        XCTAssertFalse(filter.includes(file, timestamp: cutoff.addingTimeInterval(1), on: now))
        XCTAssertTrue(filter.includes(file, timestamp: cutoff, on: now))
        filter.requireBoth = true
        XCTAssertFalse(filter.includes(file, timestamp: cutoff, on: now))
        filter.minimumBytes = 50_000_000
        XCTAssertTrue(filter.includes(file, timestamp: cutoff, on: now))
        XCTAssertFalse(filter.includes(file, timestamp: nil, on: now))
        filter.requireBoth = false
        XCTAssertTrue(filter.includes(file, timestamp: nil, on: now))
        filter.minimumBytes = 0
        XCTAssertFalse(filter.includes(file, timestamp: nil, on: now))
        filter.minimumDays = 0
        XCTAssertTrue(filter.includes(file, timestamp: nil, on: now))
    }

    func testLastUseNeverFallsBackToModificationAndSortsUnknownLast() async throws {
        let home = try fixture()
        let root = home.appending(path: "Files", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let old = try sample(root, "project.pdf")
        let recent = try sample(root, "used.pdf")
        let unknown = try sample(root, "undated.pdf")
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 100)], ofItemAtPath: unknown.url.path)
        let report = try CoveCore.Scanner(home: home).scan(.files(root))
        var query = FileQuery()
        let before = await query.results(in: report)
        XCTAssertEqual(before.map(\.url), [unknown.url])
        let dates = [old.url: report.date.addingTimeInterval(-100 * 86_400), recent.url: report.date]
        let filtered = await query.results(in: report, lastUse: dates)
        XCTAssertEqual(filtered.map(\.url), [old.url])
        query.filter = .all
        query.order = .oldest
        let oldest = await query.results(in: report, lastUse: dates)
        XCTAssertEqual(oldest.map(\.url), [old.url, recent.url, unknown.url])
        query.order = .newest
        let newest = await query.results(in: report, lastUse: dates)
        XCTAssertEqual(newest.map(\.url), [recent.url, old.url, unknown.url])
    }

    func testBackdatedUnopenedFileHasNoRecordedUsage() throws {
        let file = try sample(fixture(), "unopened.pdf")
        try FileManager.default.setAttributes([.modificationDate: Date.now.addingTimeInterval(-120 * 86_400)],
                                              ofItemAtPath: file.url.path)
        XCTAssertNil(spotlightLastUse(file.url))
    }

    func testLastUseRejectsInvalidDatesAndSkipsReplacedFiles() async throws {
        let root = try fixture()
        let good = try sample(root, "good")
        let changed = try sample(root, "changed")
        var report = Report(scope: .files(root), home: root)
        report.files = [good, changed, try sample(root, "future"), try sample(root, "zero")]
        try Data("replacement".utf8).write(to: changed.url, options: .atomic)
        let date = Date.now.addingTimeInterval(-10)
        let result = try FileQuery.lastUseDates(in: report) { url in
            XCTAssertNotEqual(url, changed.url)
            if url.lastPathComponent == "future" { return .distantFuture }
            if url.lastPathComponent == "zero" { return Date(timeIntervalSince1970: 0) }
            return date
        }
        XCTAssertEqual(result, [good.url: date])
        let snapshot = report
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await FileQuery.lastUseDates(in: snapshot)
        }
        do { _ = try await task.value; XCTFail("Cancelled query returned results") }
        catch is CancellationError {}
    }

    func testTypeAndPathScopedSelectionLeavesHiddenPicksAlone() async throws {
        let home = try fixture()
        let root = home.appending(path: "Files", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let chosen = try sample(root, "report.pdf")
        let hidden = try sample(root, "report.zip")
        _ = try sample(root, "budget.pdf")
        let report = try CoveCore.Scanner(home: home).scan(.files(root))
        var query = FileQuery()
        query.filter = .all
        query.search = "REPORT"
        let grouped = await query.grouped(in: report)
        let docs = try XCTUnwrap(grouped[.documents])
        XCTAssertEqual(docs.files, [chosen])
        XCTAssertEqual(docs.total, chosen.allocated)
        var picks = [hidden.url: hidden.allocated]
        XCTAssertEqual(docs.selectedCount(in: picks), 0)
        docs.setSelected(true, in: &picks)
        XCTAssertEqual(docs.selectedCount(in: picks), 1)
        let plan = try XCTUnwrap(TrashPlan(report: report, selection: Set(picks.keys)))
        XCTAssertEqual(Set(plan.files.map(\.url)), [chosen.url, hidden.url])
        docs.setSelected(false, in: &picks)
        XCTAssertEqual(picks, [hidden.url: hidden.allocated])
    }
}
