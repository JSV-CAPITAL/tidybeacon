import Foundation
import XCTest
@testable import CoveCore

final class StorageTimelineTests: XCTestCase {
    private let start = Date(timeIntervalSince1970: 1_800_000_000)
    private let disk = UUID()

    @discardableResult
    private func sample(_ timeline: inout StorageTimeline, _ seconds: Double, _ free: Int64,
                        volume: UUID? = nil, report: ProcessReport? = nil) -> Bool {
        let date = start + seconds
        let point = StorageTrend.Point(available: free, total: 1000, date: date)
        return timeline.observe(point, volume: volume ?? disk, threshold: 50, rapid: nil, processes: report, now: date)
    }

    func testConsentContinuousReadingsAndRecovery() throws {
        var timeline = StorageTimeline()
        sample(&timeline, 0, 500)
        XCTAssertNil(try timeline.encoded())
        timeline.reset(enabled: true)
        sample(&timeline, 10, 300)
        sample(&timeline, 20, 251)
        XCTAssertTrue(timeline.events.isEmpty)
        XCTAssertTrue(sample(&timeline, 30, 250))
        sample(&timeline, 40, 200)
        sample(&timeline, 50, 280)
        let event = try XCTUnwrap(timeline.events.first)
        XCTAssertEqual(event.status, .active)
        let swap: [(Date, Int64?)] = [(start + 10, 50), (start + 20, 110), (start + 30, 100), (start + 40, 180)]
        XCTAssertEqual(event.swapChange(swap), 130)
        XCTAssertNil(event.swapChange([swap[0], swap[3]]))
        XCTAssertNil(event.swapChange(Array(swap.dropFirst())))
        XCTAssertNil(event.swapChange([swap[0], (start + 20, nil), swap[2], swap[3]]))
        XCTAssertEqual(event.loss, 100)
        XCTAssertEqual(event.restored, 80)
        let resumed = StorageTimeline(saved: try timeline.encoded(), now: start + 51)
        XCTAssertEqual(resumed.events.first?.status, .interrupted)
        sample(&timeline, 60, 300)
        XCTAssertEqual(timeline.events.first?.status, .recovered)
        sample(&timeline, 70, 240)
        sample(&timeline, 80, 310, volume: UUID())
        XCTAssertEqual(timeline.events.first?.status, .interrupted)
        sample(&timeline, 90, 200)
        sample(&timeline, 100, 130)
        sample(&timeline, 146, 300)
        XCTAssertEqual(timeline.events.first?.status, .interrupted)
        XCTAssertEqual(timeline.events.count, 3)
    }

    func testAdaptiveSamplingNeedsComparableReadingsAndHasRollingBudget() {
        var policy = StorageTimeline.Sampling()
        func read(_ index: Int, ready: Bool = true, volume: UUID? = nil) -> Bool {
            let point = StorageTrend.Point(available: 100_000_000_000 - Int64(index) * 20_000_000,
                                           total: 500_000_000_000, date: start + Double(index * 10))
            return policy.begin(point, volume: volume ?? disk, ready: ready)
        }
        XCTAssertFalse(read(0))
        XCTAssertFalse(read(1, ready: false))
        XCTAssertTrue(read(2))
        XCTAssertFalse(read(3))
        XCTAssertFalse(read(4, volume: UUID()))
        XCTAssertFalse(read(5))
        let next = (6...91).filter { read($0) }
        XCTAssertEqual(next, [8, 14, 20])
        XCTAssertTrue(read(92))
        XCTAssertFalse(read(100))
        XCTAssertFalse(read(101, volume: UUID()))
        XCTAssertFalse(read(102))
        XCTAssertFalse(read(103, ready: false))
        XCTAssertFalse(policy.begin(nil, volume: nil, ready: true))
        XCTAssertFalse(read(104))
    }

    func testAdaptiveSamplingClosesAPlateauOnlyOnce() throws {
        var policy = StorageTimeline.Sampling()
        func point(_ seconds: Int, _ mb: Int64) -> StorageTrend.Point? {
            .init(available: mb * 1_000_000, total: 1_000_000_000, date: start + Double(seconds))
        }
        XCTAssertFalse(policy.begin(point(0, 900), volume: disk, ready: true))
        XCTAssertFalse(policy.begin(point(10, 899), volume: disk, ready: true))
        XCTAssertTrue(policy.begin(point(20, 800), volume: disk, ready: true))
        let low = point(70, 500)
        XCTAssertFalse(policy.begin(point(50, 700), volume: disk, ready: true))
        XCTAssertFalse(policy.begin(low, volume: disk, ready: true, low: low))
        XCTAssertTrue(policy.begin(point(80, 500), volume: disk, ready: true, low: low))
        for t in stride(from: 90, through: 150, by: 10) {
            XCTAssertFalse(policy.begin(point(t, 500), volume: disk, ready: true, low: low))
        }
    }

    func testBoundarySamplesSurviveHourlyCoalescingAndRankMatchesFirst() throws {
        let home = try fixture()
        let tracked: Set<TrackedFolder> = [.downloads, .runs, .worktrees]
        var timeline = StorageTimeline()
        timeline.reset(enabled: true)
        sample(&timeline, 0, 500)
        sample(&timeline, 30, 470)
        sample(&timeline, 60, 400)
        let event = try XCTUnwrap(timeline.events.first)
        var history = StorageTrend()
        for folder in tracked {
            let root = folder.location(in: home)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            let stamp = Stamp(try XCTUnwrap(directoryInfo(root)))
            let delta: Int64 = folder == .downloads ? 160 : (folder == .runs ? 40 : 60)
            for (date, bytes) in [(start - 100, Int64(50)), (start + 10, 50), (start + 61, 50 + delta), (start + 85, 900)] {
                if folder == .downloads && date == start + 10 { continue }
                let reading = StorageTrend.Measurement(folder: folder, date: date, bytes: bytes, root: stamp)
                _ = history.record(nil, watching: tracked, measured: [reading], now: start + 90,
                                   preserving: [event.start.date, event.low.date])
            }
        }
        let report = StorageTimeline.Breakdown(event, history: history, watching: tracked, excluding: [], home: home)
        XCTAssertEqual(report.rows.map(\.id), [.worktrees, .runs, .downloads])
        XCTAssertEqual(report.rows.map(\.aligned), [true, true, false])
        XCTAssertEqual(report.rows.map(\.before), [50, 50, 50])
        XCTAssertEqual(report.rows.map(\.after), [110, 90, 210])
        XCTAssertNil(report.unexplained)
        let complete = StorageTimeline.Breakdown(event, history: history, watching: [.runs, .worktrees], excluding: [], home: home)
        XCTAssertEqual(complete.unexplained, 0)
    }

    func testRapidDropCanOpenBelowThresholdWithoutBackfillingPreConsentData() throws {
        var pace = StorageTrend.Pace()
        let reserve = StorageReserve(60, binary: true)
        var timeline = StorageTimeline()
        timeline.reset(enabled: true)
        var late = timeline
        for index in 0...3 {
            let date = start + Double(index * 20)
            let point = StorageTrend.Point(available: reserve.bytes + Int64(8 - index) * 500_000_000,
                                           total: 500_000_000_000, date: date)
            pace.observe(point, volume: disk, reserve: reserve)
            timeline.observe(point, volume: disk, threshold: 10_000_000_000, rapid: pace.warning, now: date)
            if index > 0 {
                late.observe(point, volume: disk, threshold: 10_000_000_000, rapid: pace.warning, now: date)
            }
        }
        XCTAssertEqual(timeline.events.first?.loss, 1_500_000_000)
        XCTAssertEqual(timeline.events.first?.rapid, true)
        XCTAssertTrue(late.events.isEmpty)
    }

    func testEstimateRequiresCompleteComparableNonoverlappingFolderReadings() throws {
        let home = try fixture()
        let privateFolder = TrackedFolder.custom("Confidential")
        let tracked: Set<TrackedFolder> = [.runs, privateFolder]
        var timeline = StorageTimeline()
        timeline.reset(enabled: true)
        sample(&timeline, 0, 500)
        sample(&timeline, 20, 470)
        sample(&timeline, 40, 400)
        let event = try XCTUnwrap(timeline.events.first)
        var history = StorageTrend()
        for folder in tracked {
            let root = folder.location(in: home)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            let stamp = Stamp(try XCTUnwrap(directoryInfo(root)))
            let readings = [
                StorageTrend.Measurement(folder: folder, date: start, bytes: 50, root: stamp),
                StorageTrend.Measurement(folder: folder, date: start + 41, bytes: folder.managed ? 120 : 20, root: stamp)
            ]
            _ = history.record(nil, watching: tracked, measured: readings, now: start + 42)
        }
        func compare(_ folders: Set<TrackedFolder>, excluding: Set<TrackedFolder> = []) -> StorageTimeline.Breakdown {
            .init(event, history: history, watching: folders, excluding: excluding, home: home)
        }
        let report = compare(tracked)
        XCTAssertEqual(report.rows.first?.id, .runs)
        XCTAssertEqual(report.net, 40)
        XCTAssertEqual(report.unexplained, 60)
        XCTAssertNil(compare(tracked, excluding: [.runs]).unexplained)
        XCTAssertNil(compare([]).unexplained)
        XCTAssertNil(compare(tracked.union([.docker])).unexplained)
        XCTAssertTrue(compare(tracked.union([.custom("Confidential/Inside")])).rows.allSatisfy { $0.id != privateFolder })
        let stale = try XCTUnwrap(history.measurements.last)
        _ = history.record(nil, watching: tracked, measured: [
            .init(folder: stale.folder, date: start + 300, bytes: 700, root: stale.root)
        ], now: start + 300)
        XCTAssertNil(compare(tracked).unexplained)
        let archive = String(decoding: try XCTUnwrap(timeline.encoded()), as: UTF8.self)
        XCTAssertFalse(archive.contains("Confidential"))
        XCTAssertFalse(archive.contains(home.path))
    }

    func testWritesAreAnonymousContextAndNeverCountAsDiskLoss() throws {
        func report(_ second: UInt64, previous: ProcessReport?) -> ProcessReport {
            let usage = AppUsage(pid: 42, startSeconds: 1, startMicros: 0, sampled: second, busy: 1,
                                 residentBytes: 1, parent: 1, disk: (1, second * 500))
            return ProcessReport(apps: [42: ("Secret", "/Applications/Secret.app")], samples: [42: usage],
                                 previous: previous, date: start + Double(second)) { _ in nil }
        }
        var timeline = StorageTimeline()
        timeline.reset(enabled: true)
        let writes = report(8, previous: report(4, previous: nil))
        sample(&timeline, 0, 300)
        sample(&timeline, 10, 200, report: writes)
        let event = try XCTUnwrap(timeline.events.first)
        XCTAssertEqual(event.observedWrites, 2000)
        XCTAssertEqual(event.loss, 100)
        let json = String(decoding: try XCTUnwrap(timeline.encoded()), as: UTF8.self)
        for secret in [disk.uuidString, "Secret", "\"pid\"", "\"volume\""] { XCTAssertFalse(json.contains(secret)) }
        sample(&timeline, 20, 100, report: writes)
        XCTAssertNil(timeline.events.first?.observedWrites)
    }

    func testCoverageGapsIncludeSlowTraversalEvenWhenItFinishesExactlyAtTheLowPoint() throws {
        let home = try fixture()
        var timeline = StorageTimeline()
        timeline.reset(enabled: true)
        sample(&timeline, 0, 500)
        sample(&timeline, 40, 400)
        let event = try XCTUnwrap(timeline.events.first)
        let stamp = Stamp(try XCTUnwrap(directoryInfo(home)))
        let folders: Set<TrackedFolder> = [.downloads, .xcode, .runs, .movies]
        var history = StorageTrend()
        _ = history.record(nil, watching: folders, measured: [
            .init(folder: .downloads, date: start, bytes: 0, root: stamp),
            .init(folder: .downloads, date: start + 40, bytes: 100, root: stamp, started: start + 5)
        ], now: start + 42)
        let result = StorageTimeline.Breakdown(event, history: history, watching: folders,
                                               excluding: [.runs], home: home, ignored: [.movies])
        XCTAssertNil(result.unexplained)
        XCTAssertEqual(result.rows.map(\.aligned), [false])
        XCTAssertEqual(Set(result.gaps.map(\.id)), folders)
        XCTAssertEqual(Set(result.gaps.map(\.reason)).count, 4)
    }

    func testIndependentClearingRetentionAndCorruptState() throws {
        var timeline = StorageTimeline()
        timeline.reset(enabled: true)
        for index in 0...34 {
            sample(&timeline, Double(index * 20), 300)
            sample(&timeline, Double(index * 20 + 10), 200)
        }
        let data = try XCTUnwrap(timeline.encoded())
        let reopened = StorageTimeline(saved: data, now: start + 700)
        XCTAssertEqual(reopened.events.count, 32)
        XCTAssertTrue(StorageTimeline(saved: data, now: start + 700 + 604_800).events.isEmpty)
        XCTAssertTrue(StorageTimeline(saved: Data(data.dropLast())).unreadable)
        timeline.reset(enabled: true)
        XCTAssertTrue(timeline.enabled)
        XCTAssertTrue(timeline.events.isEmpty)
        timeline.reset(enabled: false)
        XCTAssertNil(try timeline.encoded())
    }
}
