import Foundation
import XCTest
@testable import CoveCore

final class CarePerformanceTests: XCTestCase {
    private let epoch = Date(timeIntervalSince1970: 1_000)
    private let gib: Int64 = 1_073_741_824
    private let burst: UInt64 = 40 * 1_024 * 1_024

    private func reading(_ second: Int, previous: ProcessReport? = nil, start: UInt64 = 1,
                         busy: UInt64 = 0, memory: Int64 = 0, written: UInt64? = 0, name: String = "Editor") -> ProcessReport {
        let sample = AppUsage(pid: 123, startSeconds: start, startMicros: 7, sampled: UInt64(second + 1) * 100,
                              busy: busy, residentBytes: memory, disk: written.map { (start, $0) })
        return ProcessReport(apps: [123: (name, nil)], samples: [123: sample], previous: previous,
                             date: epoch + Double(second)) { _ in nil }
    }

    func testShortSampleAndBriefSpikeAreObservationsOnly() throws {
        let first = reading(0)
        let second = reading(1, previous: first, busy: 80, memory: gib, written: burst)
        let cold = CarePerformance(report: second, expected: 1)
        XCTAssertEqual(cold.shortHistories, 1)
        XCTAssertEqual(cold.observations.first?.writes?.intervals, 1)
        XCTAssertEqual(CareCheck.running(cold).count, 0)
        XCTAssertFalse(cold.interrupted)
        var quiet = reading(0)
        for t in stride(from: 10, through: 60, by: 10) { quiet = reading(t, previous: quiet) }
        let spike = reading(61, previous: quiet, busy: 100)
        let measured = CarePerformance(report: spike, expected: 1)
        XCTAssertEqual(measured.shortHistories, 0)
        XCTAssertEqual(measured.observations.first?.cpuDuration, 0)
        XCTAssertEqual(CareCheck.running(measured).count, 0)
        let cooled = reading(62, previous: spike, busy: 100)
        XCTAssertTrue(CarePerformance(report: cooled).observations.isEmpty)
    }

    func testSustainedMetricsWithPressureAreCountedOnceAndResetIndependently() throws {
        var report = reading(0, memory: gib)
        for t in stride(from: 4, through: 64, by: 4) {
            report = reading(t, previous: report, busy: UInt64(t) * 80, memory: gib)
        }
        let hot = CarePerformance(report: report, expected: 1, pressure: .critical, systemCPU: 0.91)
        let app = try XCTUnwrap(hot.observations.first)
        XCTAssertTrue(app.sustainedCPU)
        XCTAssertEqual(app.cpuDuration, 60)
        XCTAssertTrue(app.sustainedMemory)
        XCTAssertEqual(app.memoryDuration, 64)
        XCTAssertTrue(hot.pressure.elevated)
        XCTAssertEqual(hot.systemCPU, 0.91)
        XCTAssertEqual(CareCheck.running(hot).count, 1)
        let quiet = reading(68, previous: report, busy: 64 * 80, memory: gib)
        let after = CarePerformance(report: quiet, expected: 1, pressure: .normal)
        XCTAssertFalse(after.pressure.elevated)
        XCTAssertNil(after.observations.first?.cpuDuration)
        XCTAssertEqual(after.observations.first?.memoryDuration, 68)
        XCTAssertEqual(CareCheck.running(after).count, 1)
    }

    func testRepeatedWritesRequireDistinctComparableRecentIntervals() {
        let start = reading(0)
        let one = reading(4, previous: start, written: burst)
        let two = reading(8, previous: one, written: 2 * burst)
        let three = reading(12, previous: two, written: 3 * burst)
        XCTAssertEqual(CareCheck.running(CarePerformance(report: two)).count, 0)
        let result = CarePerformance(report: three, expected: 1)
        XCTAssertEqual(CareCheck.running(result).count, 1)
        XCTAssertEqual(result.observations.first?.writes?.bytes, Int64(3 * burst))
        XCTAssertEqual(result.observations.first?.writes?.duration, 12)
        let idle = reading(20, previous: three, written: 3 * burst)
        XCTAssertTrue(CarePerformance(report: reading(23, previous: idle, written: 3 * burst)).observations.isEmpty)
        let reset = CarePerformance(report: reading(12, previous: two, written: 0))
        XCTAssertEqual(reset.missingWrites, 1)
        XCTAssertEqual(CareCheck.running(reset).status, .partial)
        XCTAssertEqual(CareCheck.running(reset).count, 0)
        let fast = reading(1, previous: start, written: burst)
        let faster = reading(2, previous: fast, written: 2 * burst)
        let flash = reading(3, previous: faster, written: 3 * burst)
        XCTAssertEqual(CareCheck.running(CarePerformance(report: flash)).count, 0)
    }

    func testGapsAndReplacementCannotBorrowHistoryOrRedirectLiveDetails() throws {
        var report = reading(0, memory: gib)
        for t in stride(from: 10, through: 60, by: 10) { report = reading(t, previous: report, memory: gib) }
        let original = try XCTUnwrap(CarePerformance(report: report).observations.first)
        XCTAssertTrue(original.needsReview)
        XCTAssertNotNil(original.live(in: report, at: report.date + 1))
        XCTAssertNil(original.live(in: report, at: report.date + 11))
        XCTAssertNil(original.live(in: report, at: report.date - 1))
        XCTAssertNil(original.live(in: nil))
        let reused = reading(61, previous: report, start: 2, memory: gib)
        XCTAssertNil(original.live(in: reused, at: reused.date))
        XCTAssertEqual(CareCheck.running(CarePerformance(report: reused)).count, 0)
        let renamed = reading(62, previous: report, memory: gib, name: "Other")
        XCTAssertNil(original.live(in: renamed, at: renamed.date))
        let gap = reading(71, previous: report, memory: gib)
        let resumed = CarePerformance(report: reading(72, previous: gap, memory: gib), expected: 2)
        XCTAssertTrue(resumed.interrupted)
        XCTAssertEqual(resumed.observations.first?.historyDuration, 1)
        XCTAssertEqual(CareCheck.running(resumed).count, 0)
        XCTAssertEqual(CareCheck.running(resumed).status, .partial)
        XCTAssertEqual(resumed.skipped, 1)
    }
}
