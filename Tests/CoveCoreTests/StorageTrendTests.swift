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

    func testInvestigationWithoutTrackingRanksStorageAndSeparatesReviewCandidates() throws {
        let home = try setupHome()
        let runs = TrackedFolder.runs.location(in: home)
        try fm.createDirectory(at: runs, withIntermediateDirectories: true)
        let managed = runs.appending(path: "work")
        let installer = home.appending(path: "Downloads/Setup.pkg")
        let keep = home.appending(path: "Downloads/Notes.txt")
        try Data(repeating: 1, count: 4096).write(to: installer)
        try Data(repeating: 2, count: 4096).write(to: keep)
        try Data(repeating: 3, count: 131072).write(to: managed)
        try fm.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1)], ofItemAtPath: installer.path)
        let report = try StorageInvestigation(home: home, ignoring: .init(), watching: [], history: .init(), since: .distantPast)
        XCTAssertEqual(report.items.map(\.id), [.runs, .downloads])
        XCTAssertEqual(report.reviewOrder.map(\.id), [.downloads, .runs])
        XCTAssertTrue(report.items.allSatisfy { $0.previous == nil })
        XCTAssertNil(report.items.first?.reviewBytes)
        let estimate = try XCTUnwrap(report.items.last?.reviewBytes)
        XCTAssertEqual(estimate, try XCTUnwrap(FileItem.capture(installer)).allocated)
        XCTAssertGreaterThan(try XCTUnwrap(report.items.last).reading.bytes, estimate)
        let ignored = try StorageInvestigation(home: home, ignoring: IgnoreList(paths: [managed.path]),
                                               watching: [], history: .init(), since: .distantPast)
        XCTAssertEqual(ignored.items.map(\.id), [.downloads])
        XCTAssertTrue([managed, installer, keep].allSatisfy { fm.fileExists(atPath: $0.path) })
    }

    func testStorageRecoveryUsesOnlyScopedCacheAndModelCandidates() throws {
        let home = try setupHome()
        @discardableResult
        func write(_ folder: TrackedFolder, _ path: String) throws -> URL {
            let file = folder.location(in: home).appending(path: path)
            try fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try (Data("GGUF".utf8) + Data(repeating: 7, count: 8192)).write(to: file)
            return file
        }
        let web = try write(.chrome, "Default/Cache/Cache_Data/web")
        try write(.chrome, "Default/Cookies")
        try write(.lmStudio, "bartowski/Example-GGUF/model.gguf")
        try write(.huggingFace, "models--Incomplete/index")
        try write(.ollama, "blobs/model")
        try write(.slack, "Cache_Data/index")
        try write(.slack, "Cache_Data/index-dir/the-real-index")
        try write(.codex, "Cache_Data/index")
        try write(.gemini, "Cache.db")
        func estimate(_ folder: TrackedFolder, running: Bool = false) throws -> Int64? {
            try StorageInvestigation.reviewSize(folder, home: home, rules: .init(),
                                                now: { Date().addingTimeInterval(31 * 86_400) }, isRunning: { _ in running })
        }
        for folder in [TrackedFolder.chrome, .lmStudio, .slack, .codex, .gemini] {
            XCTAssertGreaterThan(try XCTUnwrap(estimate(folder)), 0, folder.rawValue)
            XCTAssertNil(try estimate(folder, running: true), folder.rawValue)
        }
        XCTAssertEqual(try estimate(.chrome), try XCTUnwrap(FileItem.capture(web)).allocated)
        XCTAssertNil(try StorageInvestigation.reviewSize(.chrome, home: home, rules: IgnoreList(paths: [web.path]), isRunning: { _ in false }))
        XCTAssertNil(try StorageInvestigation.reviewSize(.codex, home: home, rules: .init(), isRunning: { _ in false }))
        try write(.slack, "Cache_Data/Documents")
        XCTAssertNil(try estimate(.slack))
        for folder in [TrackedFolder.huggingFace, .ollama, .docker, .worktrees, .runs, .lima, .colima] {
            XCTAssertNil(try estimate(folder))
        }
    }

    func testSpikeChecksUseOnlyPreviouslyMeasuredUnchangedTrackedRoots() throws {
        let home = try setupHome()
        let folder = TrackedFolder.downloads
        let original = folder.location(in: home)
        var history = StorageTrend()
        let reading = try XCTUnwrap(folder.measure(home: home, ignoring: .init()))
        XCTAssertTrue(history.record(nil, watching: [folder], measured: [reading], now: .now))
        try fm.createDirectory(at: TrackedFolder.runs.location(in: home), withIntermediateDirectories: true)
        try fm.createDirectory(at: TrackedFolder.movies.location(in: home), withIntermediateDirectories: true)
        try Data(repeating: 1, count: 8192).write(to: original.appending(path: "new"))
        func check() throws -> StorageInvestigation {
            try StorageInvestigation(home: home, ignoring: .init(), watching: [folder, .movies], history: history,
                                     since: .distantPast, automatic: true)
        }
        let report = try check()
        XCTAssertEqual(report.items.map(\.id), [folder])
        XCTAssertGreaterThan(try XCTUnwrap(report.items.first?.growth), 0)
        XCTAssertEqual(report.unavailable, [.movies])
        try fm.moveItem(at: original, to: home.appending(path: "Replaced"))
        try fm.createDirectory(at: original, withIntermediateDirectories: false)
        XCTAssertTrue(try check().items.isEmpty)
    }

    func testSpikeInvestigationDeduplicatesAndBoundsRetries() {
        var policy = StorageSpikeChecks()
        let start = Date()
        func begin(_ seconds: TimeInterval, spike: Bool = true, ready: Bool = true) -> Bool {
            policy.begin(spike: spike, ready: ready, now: start.addingTimeInterval(seconds))
        }
        XCTAssertFalse(begin(0, ready: false))
        XCTAssertTrue(begin(0))
        XCTAssertFalse(begin(899))
        XCTAssertTrue(begin(900))
        XCTAssertFalse(begin(4499))
        XCTAssertTrue(begin(4500))
        XCTAssertFalse(begin(9000))
        XCTAssertFalse(begin(9001, spike: false))
        XCTAssertTrue(begin(9002))
        policy.finish(complete: true)
        XCTAssertFalse(begin(12_000))
    }

    func testCustomTrackingPersistsCompatibleKeysAndRejectsUnsafeFolders() throws {
        let home = try setupHome()
        func selection(_ path: String) throws -> TrackedFolder? {
            let root = home.appending(path: path, directoryHint: .isDirectory)
            try fm.createDirectory(at: root, withIntermediateDirectories: true)
            return TrackedFolder(folder: root, home: home, ignoring: .init())
        }
        let parent = try XCTUnwrap(selection("Work"))
        let child = try XCTUnwrap(selection("Work/Projects"))
        XCTAssertEqual(parent.rawValue, "folder:Work")
        XCTAssertTrue(child.overlaps([parent], home: home))
        XCTAssertEqual(TrackedFolder.restore(["folder:Work", "folder:Work/Projects", "downloads"], home: home), [parent, .downloads])
        XCTAssertEqual(TrackedFolder.restore((0..<20).map { "folder:Data\($0)" }, home: home).count, TrackedFolder.customLimit)
        for path in ["Library/Secrets", ".ssh", "Dropbox-Personal/Files", "OneDrive", "Google Drive"] {
            XCTAssertNil(try selection(path))
        }
        for key in ["folder:", "folder:../Files", "folder:/test", "folder:Work//Data", "folder:Work/\u{0}"] {
            XCTAssertNil(TrackedFolder(rawValue: key))
        }
        let link = home.appending(path: "Link")
        try fm.createSymbolicLink(at: link, withDestinationURL: parent.location(in: home))
        XCTAssertNil(TrackedFolder(folder: link, home: home, ignoring: .init()))
        XCTAssertNil(try TrackedFolder.custom("Link").measure(home: home, ignoring: .init()))
        XCTAssertNil(try parent.measure(home: home, ignoring: IgnoreList(paths: [child.location(in: home).path])))
        let old = try JSONDecoder().decode(TrackedFolder.self, from: Data("\"lmStudio\"".utf8))
        XCTAssertEqual(old, .lmStudio)
        let encoded = try JSONEncoder().encode(TrackedFolder.presets + [child])
        XCTAssertEqual(try JSONDecoder().decode([TrackedFolder].self, from: encoded), TrackedFolder.presets + [child])
    }

    func testInvestigationComparesOnlySameTrackedFoldersInRange() throws {
        let home = try setupHome()
        let paths = [TrackedFolder.custom("Work"), .custom("Personal")]
        var history = StorageTrend()
        for folder in paths {
            let url = folder.location(in: home)
            try fm.createDirectory(at: url, withIntermediateDirectories: true)
            let initial = try XCTUnwrap(folder.measure(home: home, ignoring: .init()))
            let prior = StorageTrend.Measurement(folder: folder, date: Date().addingTimeInterval(-3600),
                                                 bytes: initial.bytes, root: initial.root)
            XCTAssertTrue(history.record(nil, watching: Set(paths), measured: [prior], now: .now))
            try Data(repeating: 1, count: 8192).write(to: url.appending(path: "report.txt"))
        }
        func matching(_ since: Date) throws -> Set<TrackedFolder> {
            let result = try StorageInvestigation(home: home, ignoring: .init(), watching: Set(paths),
                                                  history: history, since: since)
            return Set(result.items.compactMap(\.previous).map(\.folder))
        }
        XCTAssertEqual(try matching(.distantPast), Set(paths))
        XCTAssertTrue(try matching(.now).isEmpty)
        try fm.moveItem(at: home.appending(path: "Work"), to: home.appending(path: "Moved"))
        try fm.createDirectory(at: home.appending(path: "Work"), withIntermediateDirectories: false)
        XCTAssertEqual(try matching(.distantPast), [.custom("Personal")])
    }

    func testGrowthAroundLivePeakExcludesOldAndUntrackedSamples() throws {
        let home = try setupHome()
        let root = try XCTUnwrap(TrackedFolder.downloads.measure(home: home, ignoring: .init())).root
        let now = Date()
        func date(_ hours: Int) -> Date { now.addingTimeInterval(Double(hours) * 3600) }
        func size(_ folder: TrackedFolder, _ hour: Int, _ bytes: Int64) -> StorageTrend.Measurement {
            .init(folder: folder, date: date(hour), bytes: bytes, root: root)
        }
        var history = StorageTrend()
        let tracked: Set<TrackedFolder> = [.xcode, .docker, .worktrees, .downloads, .lima]
        let current = try XCTUnwrap(StorageTrend.Point(available: 20, total: 200, date: now))
        let peak = try XCTUnwrap(StorageTrend.Point(available: 100, total: 200, date: date(-4)))
        let readings = [size(.lima, -23, 1), size(.worktrees, -9, 1), size(.downloads, -6, 2),
                        size(.xcode, -5, 10), size(.docker, -5, 4), size(.worktrees, -5, 50),
                        size(.xcode, -1, 30), size(.downloads, -1, 65), size(.lima, -1, 100), size(.docker, 0, 44)]
        XCTAssertTrue(history.record(current, watching: tracked, measured: readings, now: now))
        let growth = try XCTUnwrap(history.growth(to: current, live: peak, threshold: 30, tracking: tracked.subtracting([.downloads])))
        XCTAssertEqual(growth.since, peak.date)
        XCTAssertEqual(growth.drop, 80)
        XCTAssertEqual(growth.increases.map(\.folder), [.docker, .xcode])
        XCTAssertEqual(growth.increases.map(\.bytes), [40, 20])
        XCTAssertEqual(growth.unexplained, 20)
        XCTAssertEqual(history.growth(to: current, live: peak, threshold: 30, tracking: tracked)?.unexplained, 0)
        XCTAssertNil(history.growth(to: current, live: nil, threshold: 41, tracking: [.docker]))
        let spike = try XCTUnwrap(history.growth(to: current, live: nil, threshold: 40, tracking: [.docker]))
        XCTAssertEqual(spike.drop, 0)
        XCTAssertEqual(spike.increases.first?.bytes, 40)
    }

    func testShortBurstRetainsTheLargerDailyLossAndExpiresIndependently() throws {
        let now = Date()
        func sample(_ minutes: Int, _ free: Int64, total: Int64 = 500) throws -> StorageTrend.Point {
            try XCTUnwrap(StorageTrend.Point(available: free, total: total,
                date: now.addingTimeInterval(Double(minutes) * 60)))
        }
        var hourly = StorageTrend.LivePeak(interval: 3600)
        let history = StorageTrend()
        let older = try sample(-90, 350)
        hourly.observe(older)
        hourly.observe(try sample(-45, 250))
        let current = try sample(0, 80)
        XCTAssertEqual(hourly.observe(current), 170)
        func check(_ peak: StorageTrend.Point?) -> StorageTrend.Growth? {
            history.growth(to: current, live: older, threshold: 100, tracking: [], hourlyPeak: peak)
        }
        XCTAssertEqual(check(hourly.highest)?.drop, 270)
        XCTAssertEqual(check(hourly.highest)?.lastHour, 170)
        XCTAssertEqual(check(try sample(-61, 300))?.lastHour, 0)
        XCTAssertEqual(check(try sample(-1, 300, total: 1000))?.lastHour, 0)
        XCTAssertEqual(check(try sample(5, 300))?.lastHour, 0)
        XCTAssertEqual(hourly.observe(try sample(20, 75)), 5)
    }

    func testRepeatGrowthNeedsThreeMaterialDailyRisesAndNetThreshold() throws {
        let now = Date()
        let home = try setupHome()
        let root = try XCTUnwrap(TrackedFolder.downloads.measure(home: home, ignoring: .init())).root
        func patterns(_ readings: [Int64?], tracking: Bool = true) throws -> [StorageTrend.Growth.Pattern] {
            var history = StorageTrend()
            for (day, used) in readings.enumerated() {
                guard let used else { continue }
                let date = now.addingTimeInterval(-Double(readings.count - day - 1) * 86_400)
                let point = StorageTrend.Point(available: 500 - used, total: 500, date: date)
                let item = StorageTrend.Measurement(folder: .downloads, date: date, bytes: used, root: root)
                _ = history.record(point, watching: [.downloads], measured: [item], now: now)
            }
            return history.growth(to: try XCTUnwrap(history.points.last), live: nil, threshold: 100,
                                  tracking: tracking ? [.downloads] : [])?.recurring ?? []
        }
        let observed = try patterns([0, 40, 90, 120])
        XCTAssertEqual(observed.map(\.folder), [nil, .downloads])
        XCTAssertEqual(observed.map(\.growingDays), [3, 3])
        XCTAssertEqual(observed.map(\.bytes), [120, 120])
        XCTAssertEqual(try patterns([0, 40, 90, 120], tracking: false).count, 1)
        XCTAssertTrue(try patterns([0, 80, 81, 82, 130]).isEmpty)
        XCTAssertTrue(try patterns([0, 40, 70, nil, 100, 150]).isEmpty)
        XCTAssertTrue(try patterns([0, 50, 60, 90, 10]).isEmpty)
        XCTAssertTrue(try patterns([0, 40, 70, 90]).isEmpty)
    }

    func testGrowthEstimateOffsetsShrinkingFolders() throws {
        let home = try setupHome()
        let root = try XCTUnwrap(TrackedFolder.downloads.measure(home: home, ignoring: .init())).root
        let end = Date(), start = end.addingTimeInterval(-7200)
        let tracked: Set<TrackedFolder> = [.downloads, .xcode]
        let readings: [StorageTrend.Measurement] = [
            .init(folder: .downloads, date: start, bytes: 10, root: root),
            .init(folder: .xcode, date: start, bytes: 50, root: root),
            .init(folder: .downloads, date: end, bytes: 80, root: root),
            .init(folder: .xcode, date: end, bytes: 30, root: root)
        ]
        var history = StorageTrend()
        let peak = StorageTrend.Point(available: 200, total: 250, date: start)
        let current = try XCTUnwrap(StorageTrend.Point(available: 120, total: 250, date: end))
        _ = history.record(peak, watching: tracked, measured: readings, now: end)
        let growth = try XCTUnwrap(history.growth(to: current, live: nil, threshold: 50, tracking: tracked))
        XCTAssertEqual(growth.drop, 80)
        XCTAssertEqual(growth.reductions, 20)
        XCTAssertEqual(growth.unexplained, 30)
    }

    func testForecastRequiresSustainedDailyGrowthAndRejectsGapsAndOneOffDrops() throws {
        let now = Date()
        func forecast(_ values: [Int64?], target: Int64 = 20) throws -> StorageTrend.Forecast? {
            var history = StorageTrend()
            for (index, value) in values.enumerated() {
                guard let value else { continue }
                let day = values.count - index - 1
                let sample = try XCTUnwrap(StorageTrend.Point(available: value, total: 500,
                                                           date: now.addingTimeInterval(-86_400 * Double(day))))
                _ = history.record(sample, watching: [], measured: [], now: now)
            }
            return history.forecast(at: try XCTUnwrap(history.points.last), target: target)
        }
        XCTAssertNil(try forecast([80, 70, 60]))
        XCTAssertNil(try forecast([80, 70, nil, 60, 50]))
        XCTAssertNil(try forecast([80, 80, 80, 10]))
        XCTAssertNil(try forecast([40, 30, 20, 70]))
        XCTAssertNil(try forecast([80, 70, 60, 50], target: 500))
        let estimate = try XCTUnwrap(forecast([180, 70, 60, 50]))
        XCTAssertEqual(estimate.days, 3)
        XCTAssertEqual(estimate.bytesPerDay, 10)
        XCTAssertEqual(estimate.daysToFull, 5)
        XCTAssertEqual(estimate.daysToTarget, 3)
        XCTAssertEqual(try forecast([80, 70, 60, 50], target: 65)?.daysToTarget, 0)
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
        XCTAssertNil(try folder.measure(home: home, ignoring: .init(), matching: history))
        XCTAssertTrue(history.record(nil, watching: [folder], measured: [first], now: .now))
        XCTAssertNotNil(try folder.measure(home: home, ignoring: .init(), matching: history))
        XCTAssertNil(try folder.measure(home: home, ignoring: rules, matching: history))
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
        XCTAssertNil(try folder.measure(home: home, ignoring: .init(), matching: history))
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
