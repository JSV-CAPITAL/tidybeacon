import Darwin
import XCTest
@testable import CoveCore

final class DiskWriteTests: XCTestCase {
    private let start = Date(timeIntervalSince1970: 100)

    private func report(_ seconds: UInt64, after previous: ProcessReport? = nil, app: UInt64?,
                        helper: UInt64? = 0, other: UInt64 = 0, launch: UInt64 = 1,
                        attached: Bool = true) -> ProcessReport {
        func sample(_ pid: pid_t, _ bytes: UInt64?, since: UInt64, parent: pid_t = 1) -> AppUsage {
            AppUsage(pid: pid, startSeconds: since, startMicros: 0, sampled: seconds, busy: 1,
                     residentBytes: 100, parent: parent, disk: bytes.map { (since, $0) })
        }
        let processes: [pid_t: AppUsage] = [
            42: sample(42, app, since: launch), 43: sample(43, helper, since: 4, parent: 42),
            44: sample(44, other, since: 5)
        ]
        return ProcessReport(apps: [42: ("Editor", "/Applications/Editor.app")],
                             samples: processes, previous: previous, date: start + Double(seconds)) { _ in
            attached ? "/Applications/Editor.app/Contents/Helper" : nil
        }
    }

    func testCurrentProcessExposesAMonotonicDiskCounter() throws {
        let first = try XCTUnwrap(AppUsage.read(pid: getpid(), includeWrites: true))
        let second = try XCTUnwrap(AppUsage.read(pid: getpid(), includeWrites: true))
        XCTAssertNotNil(second.writtenBytes(since: first))
        XCTAssertNil(AppUsage.read(pid: getpid())?.disk)
    }

    func testWholeIntervalsRankWritersAndCombineOnlyMatchedHelpers() throws {
        let first = report(0, app: 1000, helper: 5000)
        XCTAssertTrue(first.writesIncomplete)
        XCTAssertNil(first.apps.first?.writtenBytes)
        let next = report(4, after: first, app: 1020, helper: 5080, other: 120)
        XCTAssertFalse(next.writesIncomplete)
        let editor = try XCTUnwrap(next.apps.first)
        XCTAssertEqual(editor.writtenBytes, 100)
        XCTAssertEqual(editor.helpers.first?.writesPerSecond, 20)
        XCTAssertEqual(editor.history.last?.writtenBytes, 100)
        XCTAssertEqual(editor.reading(.writes), 25)
        XCTAssertEqual(AppUsage.Metric.writes.value(for: editor.main, cpu: nil, writesPerSecond: 25), 25)
        let end = report(9, after: next, app: 1120, helper: 5080, other: 120)
        XCTAssertEqual(end.recentWriters(since: start).map { $0.load.id }, [42, 44])
        XCTAssertEqual(end.recentWriters(since: start).map { $0.bytes }, [200, 120])
        XCTAssertEqual(end.recentWriters(since: start, until: start + 4).map { $0.bytes }, [120, 100])
        XCTAssertEqual(end.recentWriters(since: start + 1).map { $0.bytes }, [100])
        XCTAssertEqual(end.background.first?.writesPerSecond, 0)
        XCTAssertTrue(end.recentWriters(since: start + 1, until: start + 8).isEmpty)
    }

    func testMissingCounterNeverInfersZeroOrBridgesABlindInterval() {
        let first = report(0, app: 100)
        let partial = report(4, after: first, app: 160, helper: nil)
        XCTAssertTrue(partial.writesIncomplete)
        XCTAssertEqual(partial.apps.first?.writtenBytes, 60)
        let next = report(8, after: partial, app: 160, helper: 200)
        XCTAssertTrue(next.writesIncomplete)
        XCTAssertNil(next.apps.first?.writtenBytes)
        let full = report(12, after: next, app: 160, helper: 220)
        XCTAssertFalse(full.writesIncomplete)
        XCTAssertEqual(full.recentWriters(since: start).first?.bytes, 80)
        let unattached = report(0, app: 0, attached: false)
        XCTAssertNil(report(4, after: unattached, app: 0, helper: 200).apps.first?.writtenBytes)
    }

    func testClockAndProcessChangesCounterResetsAndOverflowAreRejected() {
        let first = report(1, app: 20)
        for invalid in [report(5, after: first, app: 200, launch: 2), report(20, after: first, app: 200),
                        report(1, after: first, app: 200), report(5, after: first, app: 10),
                        report(5, after: first, app: UInt64(Int64.max) + 20, helper: 1)] {
            XCTAssertNil(invalid.apps.first?.writtenBytes)
            XCTAssertTrue(invalid.writesIncomplete)
            XCTAssertTrue(invalid.recentWriters(since: start).isEmpty)
        }
        var changed = report(5, app: 100).apps[0].main
        changed.disk = (42, 100)
        XCTAssertNil(changed.writtenBytes(since: first.apps[0].main))
    }

    func testBackgroundWriteHistoryIsBoundedByTimeAndSampleCount() {
        for step in [UInt64(1), 4] {
            var current = report(0, app: 0)
            for i in 1...210 {
                current = report(step * UInt64(i), after: current, app: 0, other: UInt64(i))
            }
            XCTAssertEqual(current.recentWriters(since: start).first?.bytes, step == 1 ? 200 : 150)
        }
    }
}
