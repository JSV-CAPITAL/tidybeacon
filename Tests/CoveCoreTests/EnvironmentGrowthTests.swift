import Foundation
import XCTest
@testable import CoveCore

final class EnvironmentGrowthTests: XCTestCase {
    private let fm = FileManager.default

    @discardableResult
    private func write(_ base: URL, _ name: String, size: Int = 16384) throws -> URL {
        let url = base.appending(path: name)
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(repeating: 5, count: size).write(to: url)
        return url
    }

    private func read(_ folder: TrackedFolder, _ home: URL) throws -> StorageTrend.Measurement {
        try XCTUnwrap(folder.measure(home: home, ignoring: .init(), includeResources: true))
    }

    func testDiskGrowthAndOtherFilesBalanceWithoutCountingChildrenTwice() throws {
        let home = try fixture()
        for (folder, disk) in [(TrackedFolder.docker, "Docker.raw"), (.colima, "_disks/qa/datadisk"),
                               (.lima, "local/diffdisk"), (.colima, "local/basedisk")] {
            let base = folder.location(in: home)
            let file = try write(base, disk)
            let before = try read(folder, home)
            XCTAssertNil(try folder.measure(home: home, ignoring: .init())?.resources)
            let stream = try FileHandle(forWritingTo: file)
            try stream.seekToEnd()
            try stream.write(contentsOf: Data(repeating: 3, count: 65536))
            try stream.close()
            try write(base, "log-\(file.lastPathComponent)")
            let after = try read(folder, home)
            var history = StorageTrend()
            XCTAssertTrue(history.record(nil, watching: [folder], measured: [before, after], now: .now, includeResources: true))
            let point = try XCTUnwrap(StorageTrend.Point(available: 50, total: 100))
            let spike = try XCTUnwrap(history.growth(to: point, live: nil, threshold: 1, tracking: [folder])?.increases.first)
            let growth = try XCTUnwrap(history.environmentGrowth(folder, from: spike.from, to: spike.to))
            let row = try XCTUnwrap(growth.rows.first)
            XCTAssertEqual(row.name, disk)
            XCTAssertEqual(row.status, .matched)
            XCTAssertGreaterThan(try XCTUnwrap(row.change), 0)
            XCTAssertGreaterThan(try XCTUnwrap(growth.remainder), 0)
            XCTAssertEqual((row.change ?? 0) + (growth.remainder ?? 0), spike.bytes)
            XCTAssertEqual(growth.inspect(row, home: home, ignoring: .init())?.url.path, file.path)
            XCTAssertNil(history.environmentGrowth(folder, from: .distantPast)?.rows.first?.change)
            XCTAssertNil(history.environmentGrowth(folder, to: .distantPast))
        }
    }

    func testNamesNeverAuthorizeReplacedRootsEntriesOrLinks() throws {
        let home = try fixture()
        let root = TrackedFolder.worktrees.location(in: home)
        try write(root, "keep/.git")
        try write(root, "moved/note")
        try write(root, "old/note")
        let initial = try read(.worktrees, home)
        let baseline = try XCTUnwrap(EnvironmentGrowth(nil, initial))
        let keep = try XCTUnwrap(baseline.rows.first { $0.name == "keep" })
        XCTAssertNil(keep.change)
        try fm.moveItem(at: root.appending(path: "keep"), to: home.appending(path: "elsewhere"))
        try fm.createSymbolicLink(at: root.appending(path: "keep"), withDestinationURL: home.appending(path: "elsewhere"))
        XCTAssertNil(baseline.inspect(keep, home: home, ignoring: .init()))
        try fm.removeItem(at: root.appending(path: "keep"))
        try write(root, "keep/new")
        try fm.moveItem(at: root.appending(path: "moved"), to: root.appending(path: "renamed"))
        try fm.moveItem(at: root.appending(path: "old"), to: home.appending(path: "outside"))
        try write(root, "added/note")
        let current = try read(.worktrees, home)
        let result = try XCTUnwrap(EnvironmentGrowth(initial, current))
        let states = Dictionary(uniqueKeysWithValues: result.rows.map { ($0.name, $0.status) })
        XCTAssertEqual(states, ["keep": .replaced, "renamed": .matched, "old": .removed, "added": .added])
        XCTAssertNil(baseline.inspect(keep, home: home, ignoring: .init()))
        let rules = IgnoreList(paths: [root.appending(path: "added/note").path])
        XCTAssertNil(try TrackedFolder.worktrees.measure(home: home, ignoring: rules, includeResources: true))
        XCTAssertNil(result.inspect(try XCTUnwrap(result.rows.first), home: home, ignoring: rules))
        try fm.moveItem(at: root, to: home.appending(path: "retired"))
        try write(root, "added/note")
        XCTAssertNil(EnvironmentGrowth(current, try read(.worktrees, home))?.from)
        XCTAssertNil(result.inspect(try XCTUnwrap(result.rows.first), home: home, ignoring: .init()))
    }

    func testAmbiguousItemsAreExcludedAndDamagedDetailsRejected() throws {
        let home = try fixture()
        let root = TrackedFolder.runs.location(in: home)
        let linked = try write(root, "shared/file")
        try fm.linkItem(at: linked, to: home.appending(path: "external"))
        let prior = try read(.runs, home)
        XCTAssertTrue(try XCTUnwrap(prior.resources).partial)
        XCTAssertTrue(try XCTUnwrap(prior.resources).entries.isEmpty)
        try write(root, "new/file")
        var next = try read(.runs, home)
        let report = try XCTUnwrap(EnvironmentGrowth(prior, next))
        XCTAssertEqual(report.rows.map(\.status), [.unknown])
        XCTAssertEqual(report.remainder, report.folderChange)
        let entry = try XCTUnwrap(next.resources?.entries.first)
        for bad in ["../file", "a/b", ".hidden", "x\n"] {
            next.resources?.entries = [.init(name: bad, identity: entry.identity, bytes: 0)]
            XCTAssertNil(EnvironmentGrowth(prior, next))
        }
        next.resources?.entries = [entry, entry]
        XCTAssertNil(EnvironmentGrowth(prior, next))
        next.resources?.entries = [.init(name: entry.name, identity: entry.identity, bytes: Int64.max)]
        XCTAssertNil(EnvironmentGrowth(prior, next))
    }

    func testHistoryKeepsBoundedDetailAndDoesNotInventNewItemsAtLimits() throws {
        let home = try fixture()
        let root = TrackedFolder.runs.location(in: home)
        try write(root, "large/log")
        for index in 0..<EnvironmentSnapshot.limit {
            try fm.createDirectory(at: root.appending(path: "empty-\(index)"), withIntermediateDirectories: false)
        }
        let sample = try read(.runs, home)
        let detail = try XCTUnwrap(sample.resources)
        XCTAssertEqual(detail.entries.count, EnvironmentSnapshot.limit)
        XCTAssertTrue(detail.partial)
        XCTAssertEqual(detail.entries.first?.name, "large")
        var history = StorageTrend()
        let readings = (0..<10).map { index in
            StorageTrend.Measurement(folder: .runs, date: sample.date.addingTimeInterval(Double(index - 10) * 7200),
                                     bytes: sample.bytes, root: sample.root, resources: detail)
        }
        XCTAssertTrue(history.record(nil, watching: [.runs], measured: readings, now: .now, includeResources: true))
        XCTAssertEqual(history.measurements.count, 10)
        XCTAssertEqual(detail.entries.count, 1024)
        XCTAssertEqual(history.measurements.compactMap(\.resources).count, 2)
        XCTAssertNil(history.environmentGrowth(.runs, from: readings[0].date)?.from)
        XCTAssertEqual(history.environmentGrowth(.runs)?.from, readings[8].date)
        XCTAssertTrue(history.record(nil, watching: [], measured: [], now: .now, includeResources: true))
        XCTAssertTrue(history.measurements.isEmpty)
    }

    func testDetailOptInExpiryAndClearPreserveOldTotals() async throws {
        let home = try fixture()
        try fm.createDirectory(at: home.appending(path: "Library/Application Support"), withIntermediateDirectories: true)
        let root = TrackedFolder.runs.location(in: home)
        try write(root, "sample-run/private-child")
        let store = StorageTrendStore(home: home)
        let reading = try read(.runs, home)
        let old = try await store.update(point: nil, watching: [.runs], measured: [reading])
        XCTAssertNil(old.environmentGrowth(.runs))
        let detail = try await store.update(point: nil, watching: [.runs], measured: [read(.runs, home)], includeResources: true)
        let encoded = String(decoding: try JSONEncoder().encode(detail), as: UTF8.self)
        XCTAssertTrue(encoded.contains("sample-run"))
        XCTAssertFalse(encoded.contains("private-child"))
        let reopened = StorageTrendStore(home: home)
        var saved = try await reopened.update(point: nil, watching: [.runs], measured: [read(.runs, home)], includeResources: true)
        XCTAssertNotNil(saved.environmentGrowth(.runs)?.from)
        XCTAssertTrue(saved.record(nil, watching: [.runs], measured: [], now: Date().addingTimeInterval(8 * 86400), includeResources: true))
        XCTAssertNil(saved.environmentGrowth(.runs))
        let cleared = try await reopened.update(point: nil, watching: [.runs], includeResources: false)
        XCTAssertFalse(String(decoding: try JSONEncoder().encode(cleared), as: UTF8.self).contains("sample-run"))
        XCTAssertEqual(cleared.measurements.count, saved.measurements.count)
        XCTAssertEqual(cleared.measurements.last?.bytes, reading.bytes)
    }
}
