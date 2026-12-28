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
