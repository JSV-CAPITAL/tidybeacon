import Foundation
import XCTest
@testable import CoveCore

final class WorkerGroupTests: XCTestCase {
    private let epoch = Date(timeIntervalSince1970: 1_800_000_000)
    private let mib: Int64 = 1_048_576

    private func report(_ t: Int, previous: ProcessReport? = nil, count: Int = 8,
                        parentStart: UInt64 = 1, start: UInt64 = 10, active: Bool = true,
                        missingDisk: pid_t? = nil, root: String = "/tools",
                        paths: [pid_t: String] = [:], unavailable: Set<pid_t> = []) -> ProcessReport {
        let tick = UInt64(t)
        let parent = AppUsage(pid: 42, startSeconds: parentStart, startMicros: 0, sampled: (tick + 1) * 100,
                              busy: 0, residentBytes: 10, disk: (parentStart, 0))
        var rows = [parent.pid: parent]
        for index in 0..<count {
            let pid = pid_t(200 + index)
            let writes: UInt64 = active ? tick * 2 * 1_048_576 : 0
            rows[pid] = AppUsage(pid: pid, startSeconds: start, startMicros: UInt64(index),
                                 sampled: (tick + 1) * 100, busy: active ? tick * 12 : 0,
                                 residentBytes: active ? 128 * mib : 0,
                                 parent: parent.pid, name: "worker",
                                 disk: pid == missingDisk ? nil : (start, writes))
        }
        return ProcessReport(apps: [42: ("Editor", "/Applications/Editor.app")], samples: rows,
                             previous: previous, date: epoch + Double(t)) { pid in
            if unavailable.contains(pid) { return nil }
            if pid == 42 { return "/Applications/Editor.app/Contents/MacOS/Editor" }
            return paths[pid] ?? root + "/worker"
        }
    }

    func testTimelineUsesOnlyFreshAnonymousAggregatesAndCountsWritesOnce() throws {
        var scan = report(0)
        for t in stride(from: 4, through: 64, by: 4) { scan = report(t, previous: scan) }
        var timeline = PerformanceTimeline()
        timeline.reset(enabled: true, now: epoch)
        func capture(_ t: Double, _ report: ProcessReport) {
            timeline.observe(at: epoch + t, cpu: 0.5, pressure: .warning, thermal: .nominal,
                             swap: nil, free: nil, diskDate: epoch + t, report: report)
        }
        capture(64, scan)
        let event = try XCTUnwrap(timeline.episodes.first { $0.signal == .workers })
        XCTAssertEqual(event.onset.workers, 8)
        XCTAssertEqual(event.onset.writesPerSecond, 16 * mib)
        XCTAssertFalse(event.onset.writesPartial)
        let partial = report(68, previous: scan, missingDisk: 200)
        capture(68, partial)
        let pressure = try XCTUnwrap(timeline.episodes.first { $0.signal == .pressure })
        XCTAssertEqual(pressure.last.writesPerSecond, 14 * mib)
        XCTAssertTrue(pressure.last.writesPartial)
        capture(76, partial)
        capture(80, partial)
        let stale = try XCTUnwrap(timeline.episodes.first { $0.signal == .pressure })
        XCTAssertNil(stale.last.workers)
        XCTAssertNil(stale.last.writesPerSecond)
        XCTAssertEqual(timeline.episodes.first { $0.signal == .workers }?.status, .interrupted)
        let json = String(decoding: try XCTUnwrap(timeline.encoded()), as: UTF8.self)
        for value in ["Editor", "/tools", "Applications", "pid", "parent", "path"] {
            XCTAssertFalse(json.contains(value))
        }
    }

    func testObservedLoadCountsOnceWithoutCreatingAnAppOrIncidentTarget() throws {
        var scan = report(0)
        for t in stride(from: 4, through: 64, by: 4) { scan = report(t, previous: scan) }
        let care = CarePerformance(report: scan, pressure: .warning, swapUsed: mib)
        let group = try XCTUnwrap(care.workers.first)
        XCTAssertEqual(group.members.count, 8)
        XCTAssertFalse(group.partial)
        XCTAssertTrue(group.sustainedCPU)
        XCTAssertTrue(group.sustainedMemory)
        XCTAssertEqual(try XCTUnwrap(group.reading.cpu), 0.96, accuracy: 0.0001)
        XCTAssertEqual(group.reading.residentBytes, 1_024 * mib)
        XCTAssertEqual(group.reading.writesPerSecond, 16 * mib)
        XCTAssertTrue(group.writes?.repeated == true)
        XCTAssertEqual(care.swapUsed, mib)
        XCTAssertTrue(care.observations.isEmpty)
        XCTAssertEqual(CareCheck.running(care).count, 1)
        XCTAssertEqual(scan.background.count, 8)
        XCTAssertEqual(scan.recentWriters(since: epoch).count, 8)
        var incidents = PerformanceIncidents()
        incidents.observe(scan, pressure: true, timeouts: [])
        XCTAssertTrue(incidents.active.isEmpty)
    }

    func testHelpersAndOtherBinariesAreExcludedAndUncertainParentsSkipped() throws {
        let scan = report(0, count: 5, paths: [
            200: "/Applications/Editor.app/Contents/Helpers/worker",
            201: "/another/worker"
        ], unavailable: [202])
        XCTAssertEqual(scan.apps.first?.helperCount, 1)
        XCTAssertEqual(scan.workers.count, 1)
        XCTAssertEqual(scan.workers.first?.members.map(\.pid), [203, 204])
        XCTAssertTrue(scan.workersIncomplete)
        XCTAssertTrue(report(0, parentStart: 11).workers.isEmpty)
        XCTAssertTrue(report(0, unavailable: [42]).workers.isEmpty)
        XCTAssertTrue(report(0, root: "relative").workers.isEmpty)
        XCTAssertTrue(report(0, count: 1).workers.isEmpty)
    }

    func testChurnAndMissingCountersKeepOnlyComparablePositiveRates() throws {
        let first = report(0, count: 4)
        let more = report(4, previous: first, missingDisk: 200)
        let group = try XCTUnwrap(more.workers.first)
        XCTAssertTrue(group.rapidGrowth)
        XCTAssertTrue(group.partial)
        XCTAssertEqual(group.reading.writesPerSecond, 6 * mib)
        XCTAssertEqual(try XCTUnwrap(group.reading.cpu), 0.48, accuracy: 0.0001)
        XCTAssertNil(group.members.last?.cpu)
        XCTAssertEqual(CareCheck.running(CarePerformance(report: more)).count, 1)
        let partial = report(4, previous: report(0, active: false), active: false, missingDisk: 200)
        XCTAssertNil(partial.workers.first?.reading.writtenBytes)
        XCTAssertEqual(CareCheck.running(CarePerformance(report: partial)).status, .partial)
    }

    func testReplacedWorkersParentExecutableAndGapsCannotBorrowHistory() throws {
        let initial = report(0, count: 4)
        let id = try XCTUnwrap(initial.workers.first?.id)
        for scan in [report(4, previous: initial, start: 12), report(4, previous: initial, parentStart: 2),
                     report(4, previous: initial, root: "/other"), report(11, previous: initial)] {
            let group = try XCTUnwrap(scan.workers.first)
            XCTAssertNotEqual(group.id, id)
            XCTAssertFalse(group.needsReview)
            XCTAssertNil(group.reading.cpu)
            XCTAssertNil(group.reading.writtenBytes)
            XCTAssertEqual(group.since, scan.date)
        }
    }

    func testLargeIdleGroupRequiresMinuteAndOnlyOptedInIdentifiedParentGetsDailyFlag() throws {
        var history = PerformanceHistory()
        var scan = report(0, count: 16, active: false)
        let key = try XCTUnwrap(scan.apps.first?.main.instance)
        let apps = [key: PerformanceHistory.App(bundleID: "org.example.editor", version: "1")]
        for t in stride(from: 4, through: 56, by: 4) { scan = report(t, previous: scan, count: 16, active: false) }
        XCTAssertFalse(try XCTUnwrap(scan.workers.first).needsReview)
        scan = report(60, previous: scan, count: 16, active: false)
        XCTAssertTrue(try XCTUnwrap(scan.workers.first).sustainedCount)
        XCTAssertFalse(history.observe(scan, apps: apps, pressure: false, timeouts: [:]))
        XCTAssertNil(try history.archive())
        history.reset(enabled: true, now: scan.date)
        XCTAssertFalse(history.observe(scan, apps: apps, pressure: false, timeouts: [:]))
        for t in stride(from: 64, through: 120, by: 4) { scan = report(t, previous: scan, count: 16, active: false) }
        XCTAssertFalse(history.observe(scan, apps: [:], pressure: false, timeouts: [:]))
        XCTAssertTrue(history.observe(scan, apps: apps, pressure: false, timeouts: [:]))
        XCTAssertFalse(history.observe(scan, apps: apps, pressure: false, timeouts: [:]))
        XCTAssertEqual(history.summaries.first?.days(.workers), 1)
        let saved = try XCTUnwrap(history.archive())
        let text = String(decoding: saved, as: UTF8.self)
        XCTAssertFalse(text.contains("/tools"))
        XCTAssertFalse(text.contains("200.10.0"))
        XCTAssertFalse(text.contains(key))
        XCTAssertEqual(PerformanceHistory(saved: saved, now: scan.date).summaries.first?.days(.workers), 1)
        history.reset(enabled: false)
        XCTAssertNil(try history.archive())
    }
}
