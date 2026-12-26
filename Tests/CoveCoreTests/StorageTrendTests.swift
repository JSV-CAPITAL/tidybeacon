import Darwin
import Foundation
import XCTest
@testable import CoveCore

final class StorageTrendTests: XCTestCase {
    private let fm = FileManager.default

    func testHourlyReadingsExpireAndRapidDropUsesRecentPeakOnSameVolume() throws {
        var history = StorageTrend()
        let now = Date()
        func sample(_ hours: Int, _ free: Int64, _ total: Int64 = 100) throws -> StorageTrend.Point {
            try XCTUnwrap(StorageTrend.Point(available: free, total: total,
                                            date: now.addingTimeInterval(Double(hours) * 3600)))
        }
        XCTAssertNil(StorageTrend.Point(available: nil, total: 100))
        XCTAssertNil(StorageTrend.Point(available: 101, total: 100))
        XCTAssertNil(StorageTrend.Point(available: -1, total: 100))
        for (hour, free) in [(-2161, 100), (-25, 90), (-23, 80), (-2, 75), (0, 50)] {
            let item = try sample(hour, Int64(free))
            XCTAssertTrue(history.record(item, watching: [], measured: [], now: item.date))
        }
        XCTAssertEqual(history.points.map(\.free), [90, 80, 75, 50])
        XCTAssertEqual(history.drop(to: try sample(0, 50)), 30)
        XCTAssertEqual(history.drop(to: try sample(0, 83)), 0)
        XCTAssertEqual(history.drop(to: try sample(0, 10, 120)), 0)
        let recent = try XCTUnwrap(StorageTrend.Point(available: 48, total: 100, date: now.addingTimeInterval(30)))
        XCTAssertFalse(history.record(recent, watching: [], measured: [], now: recent.date))
        var live = StorageTrend.LivePeak()
        XCTAssertEqual(live.observe(try sample(0, 70)), 0)
        XCTAssertEqual(live.observe(recent), 22)
        XCTAssertEqual(live.observe(try sample(25, 30)), 0)
        let resized = try sample(1, 10, 120)
        XCTAssertEqual(live.observe(resized), 0)
        XCTAssertTrue(history.record(resized, watching: [], measured: [], now: resized.date))
        XCTAssertEqual(history.points.map(\.free), [10])
    }

    private func setupHome() throws -> URL {
        let home = try fixture()
        for path in ["Library/Application Support", "Downloads"] {
            try fm.createDirectory(at: home.appending(path: path), withIntermediateDirectories: true)
        }
        return home
    }

    func testFolderMeasurementsProtectExcludedReplacedAndLinkedFolders() throws {
        let home = try setupHome()
        let folder = TrackedFolder.downloads
        let downloads = folder.location(in: home)
        let item = downloads.appending(path: "private.txt")
        try Data(repeating: 1, count: 4096).write(to: item)
        var rules = IgnoreList()
        rules.insert(item)
        XCTAssertNil(try folder.measure(home: home, ignoring: rules))
        let first = try XCTUnwrap(folder.measure(home: home, ignoring: .init()))
        var history = StorageTrend()
        XCTAssertTrue(history.record(nil, watching: [folder], measured: [first], now: .now))
        let next = downloads.appending(path: "other.txt")
        try Data(repeating: 2, count: 8192).write(to: next)
        let second = try XCTUnwrap(folder.measure(home: home, ignoring: .init()))
        XCTAssertTrue(history.record(nil, watching: [folder], measured: [second], now: .now))
        XCTAssertEqual(history.measurements.count, 2)
        XCTAssertEqual(history.changes(since: first.date, until: second.date)[folder], second.bytes - first.bytes)
        XCTAssertNil(history.changes(since: second.date, until: second.date)[folder])
        XCTAssertEqual(second.bytes - first.bytes, try XCTUnwrap(FileItem.capture(next)).allocated)
        let old = home.appending(path: "Previous")
        try fm.moveItem(at: downloads, to: old)
        try fm.createSymbolicLink(at: downloads, withDestinationURL: old)
        XCTAssertNil(try folder.measure(home: home, ignoring: .init()))
        try fm.removeItem(at: downloads)
        try fm.createDirectory(at: downloads, withIntermediateDirectories: false)
        let replacement = try XCTUnwrap(folder.measure(home: home, ignoring: .init()))
        XCTAssertTrue(history.record(nil, watching: [folder], measured: [replacement], now: .now))
        XCTAssertEqual(history.measurements.map(\.bytes), [0])
        XCTAssertTrue(history.changes(since: first.date, until: .now).isEmpty)
        XCTAssertTrue(history.record(nil, watching: [], measured: [], now: .now))
        XCTAssertTrue(history.measurements.isEmpty)
    }

    func testOptedInEnvironmentsSkipPipesAndAllowGitMarkersWithoutFollowingLinks() throws {
        let home = try setupHome()
        for folder in [TrackedFolder.lima, .colima, .docker, .worktrees, .runs, .gemini] {
            let root = folder.location(in: home)
            try fm.createDirectory(at: root, withIntermediateDirectories: true)
            let file = root.appending(path: folder == .gemini ? "Cache.db" : "sample")
            try Data(repeating: 7, count: 8192).write(to: file)
            if folder != .gemini {
                XCTAssertEqual(mkfifo(root.appending(path: "pipe").path, 0o600), 0)
                try fm.createDirectory(at: root.appending(path: ".git"), withIntermediateDirectories: false)
                try fm.createSymbolicLink(at: root.appending(path: "link"), withDestinationURL: home)
            }
            let sample = try XCTUnwrap(folder.measure(home: home, ignoring: .init()))
            XCTAssertEqual(sample.bytes, try XCTUnwrap(FileItem.capture(file)).allocated)
            XCTAssertNil(try folder.measure(home: home, ignoring: IgnoreList(paths: [file.path])))
        }
    }

    func testStorageHistoryPersistsNoNamesAndRejectsStaleOrCorruptArchives() async throws {
        let home = try setupHome()
        let path = home.appending(path: "Library/Application Support/DiskCove/StorageTrends.json")
        let folder = TrackedFolder.downloads
        try Data([1]).write(to: folder.location(in: home).appending(path: "SecretDocument.txt"))
        let measurement = try XCTUnwrap(folder.measure(home: home, ignoring: .init()))
        let initial = StorageTrendStore(home: home)
        let point = try XCTUnwrap(StorageTrend.Point(available: 15, total: 100))
        _ = try await initial.update(point: point, watching: [folder], measured: [measurement])
        let text = try String(contentsOf: path, encoding: .utf8)
        XCTAssertFalse(text.contains("SecretDocument"))
        XCTAssertFalse(text.contains(home.path))
        XCTAssertEqual(try XCTUnwrap(metadata(path)).st_mode & 0o077, 0)
        let reopened = StorageTrendStore(home: home)
        let fresh = try await reopened.update(point: nil, watching: [folder])
        XCTAssertEqual(fresh.points.first?.free, 15)
        XCTAssertEqual(fresh.measurements.first?.bytes, measurement.bytes)
        let after = try await reopened.update(point: nil, watching: [])
        XCTAssertTrue(after.measurements.isEmpty)
        do { try await initial.clear(); XCTFail("Cleared history from another writer") } catch {}
        let damaged = Data("unreadable".utf8)
        try damaged.write(to: path)
        let invalid = StorageTrendStore(home: home)
        do { _ = try await invalid.update(point: point, watching: []); XCTFail("Accepted malformed history") } catch {}
        XCTAssertEqual(try Data(contentsOf: path), damaged)
        try await invalid.clear()
        XCTAssertFalse(fm.fileExists(atPath: path.path))
    }
}
