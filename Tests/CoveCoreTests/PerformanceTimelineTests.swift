import Foundation
import XCTest
@testable import CoveCore

final class PerformanceTimelineTests: XCTestCase {
    private let epoch = Date(timeIntervalSince1970: 1_800_000_000)

    private func recording() -> PerformanceTimeline {
        var timeline = PerformanceTimeline()
        timeline.reset(enabled: true, now: epoch)
        return timeline
    }

    @discardableResult
    private func read(_ timeline: inout PerformanceTimeline, _ time: Double, cpu: Double? = 0.1,
                      pressure: CarePerformance.Pressure = .normal, heat: ProcessInfo.ThermalState = .nominal,
                      swap: Int64? = nil, free: Int64? = nil, diskDate: Date? = nil) -> Bool {
        timeline.observe(at: epoch + time, cpu: cpu, pressure: pressure, thermal: heat,
                         swap: swap, free: free, diskDate: diskDate ?? (epoch + time), report: nil)
    }

    func testOptInClearAndDisableDiscardPendingAndRecordedSamples() throws {
        var timeline = PerformanceTimeline()
        XCTAssertFalse(read(&timeline, 0, heat: .critical))
        XCTAssertFalse(timeline.enabled)
        XCTAssertTrue(timeline.episodes.isEmpty)
        XCTAssertNil(try timeline.encoded())

        timeline.reset(enabled: true, now: epoch)
        for t in stride(from: 0, through: 50, by: 5) {
            read(&timeline, Double(t), cpu: 1, heat: .serious)
        }
        XCTAssertEqual(timeline.episodes.count, 1)
        timeline.reset(enabled: true, now: epoch + 51)
        read(&timeline, 60, cpu: 1)
        XCTAssertTrue(timeline.episodes.isEmpty)
        XCTAssertNil(timeline.lastGap)
        XCTAssertTrue(try PerformanceTimeline(saved: timeline.encoded(), now: epoch + 61).enabled)
        read(&timeline, 65, pressure: .critical)
        timeline.reset(enabled: false, now: epoch + 65)
        XCTAssertNil(try timeline.encoded())
        XCTAssertTrue(timeline.episodes.isEmpty)
    }

    func testCPUOnsetSurvivesConfirmationAndRecoveryIsIndependentOfPressure() throws {
        var timeline = recording()
        for t in stride(from: 0, through: 55, by: 5) {
            XCTAssertFalse(read(&timeline, Double(t), cpu: t == 20 ? 0.99 : 0.90,
                                swap: Int64(t), free: Int64(100 - t)))
        }
        XCTAssertTrue(timeline.episodes.isEmpty)
        XCTAssertTrue(read(&timeline, 60, cpu: 0.91, pressure: .warning))
        XCTAssertEqual(timeline.episodes.count, 2)
        read(&timeline, 65, cpu: 0.81, pressure: .critical, heat: .serious)
        XCTAssertTrue(timeline.episodes.allSatisfy { $0.status == .active })
        read(&timeline, 70, cpu: 0.8, pressure: .warning, heat: .critical, swap: 70, free: 30)
        let event = try XCTUnwrap(timeline.episodes.first { $0.signal == .cpu })
        XCTAssertEqual(event.onset.date, epoch)
        XCTAssertEqual(event.peak.date, epoch + 20)
        XCTAssertEqual(event.peak.cpu, 0.99)
        XCTAssertEqual(event.peak.free, 80)
        XCTAssertEqual(event.peak.swap, 20)
        XCTAssertEqual(event.status, .recovered)
        XCTAssertEqual(event.last.swap, 70)
        XCTAssertEqual(event.last.free, 30)
        XCTAssertEqual(event.last.pressure, .warning)
        XCTAssertEqual(timeline.episodes.filter { $0.status == .active }.count, 2)
        read(&timeline, 75)
        XCTAssertTrue(timeline.episodes.allSatisfy { $0.status == .recovered })
        XCTAssertEqual(timeline.episodes.first { $0.signal == .pressure }?.peak.date, epoch + 65)
        XCTAssertEqual(timeline.episodes.first { $0.signal == .thermal }?.peak.date, epoch + 70)
    }

    func testMissingSamplesBreakContinuityWithoutInferringRecovery() throws {
        var timeline = recording()
        for t in stride(from: 0, through: 50, by: 10) { read(&timeline, Double(t), cpu: 0.95) }
        read(&timeline, 61, cpu: 0.99)
        XCTAssertTrue(timeline.episodes.isEmpty)
        XCTAssertEqual(timeline.lastGap, epoch + 61)
        for t in stride(from: 71, through: 121, by: 10) { read(&timeline, Double(t), cpu: 0.99) }
        read(&timeline, 122, cpu: nil, pressure: .warning)
        XCTAssertEqual(timeline.episodes.first { $0.signal == .cpu }?.status, .interrupted)
        read(&timeline, 124, pressure: .unknown, heat: .serious)
        XCTAssertEqual(timeline.episodes.first { $0.signal == .pressure }?.status, .interrupted)
        read(&timeline, 150)
        XCTAssertEqual(timeline.episodes.count, 3)
        XCTAssertTrue(timeline.episodes.allSatisfy { $0.status == .interrupted })
        XCTAssertEqual(timeline.episodes.first { $0.signal == .thermal }?.last.date, epoch + 124)
        XCTAssertEqual(timeline.lastGap, epoch + 150)
    }

    func testUnavailableOrInvalidContextIsNeverReportedAsZero() throws {
        var timeline = recording()
        read(&timeline, 0, cpu: .nan, pressure: .unknown, heat: .serious, swap: -1, free: 900, diskDate: epoch - 1)
        read(&timeline, 5, cpu: 2, heat: .critical, free: -1)
        for t in stride(from: 10, through: 30, by: 5) {
            read(&timeline, Double(t), heat: .critical, free: 900, diskDate: epoch)
        }
        let event = try XCTUnwrap(timeline.episodes.first)
        XCTAssertNil(event.onset.cpu)
        XCTAssertNil(event.onset.free)
        XCTAssertNil(event.onset.swap)
        XCTAssertNil(event.onset.workers)
        XCTAssertNil(event.onset.writesPerSecond)
        XCTAssertNil(event.peak.cpu)
        XCTAssertNil(event.peak.free)
        XCTAssertNil(event.last.free)
        XCTAssertNotNil(try timeline.encoded())
    }

    func testRestartExpiresOldEventsAndCannotResumeAnInterruptedEvent() throws {
        var timeline = recording()
        read(&timeline, 0, heat: .critical)
        read(&timeline, 3)
        read(&timeline, 5, pressure: .warning)
        let saved = try XCTUnwrap(timeline.encoded())
        var restored = PerformanceTimeline(saved: saved, now: epoch + 6)
        XCTAssertEqual(restored.episodes.first?.status, .interrupted)
        XCTAssertEqual(restored.episodes.last?.status, .recovered)
        XCTAssertEqual(restored.lastGap, epoch + 6)
        let expiry = Double(7 * 24 * 3600)
        XCTAssertEqual(PerformanceTimeline(saved: saved, now: epoch + expiry).episodes.count, 1)
        XCTAssertTrue(read(&restored, expiry + 6))
        XCTAssertTrue(restored.episodes.isEmpty)
        XCTAssertNil(restored.lastGap)
        XCTAssertTrue(PerformanceTimeline(saved: saved, now: epoch - 60).episodes.isEmpty)
    }

    func testBoundedArchiveAndUnreadableDataDisableRecordingUntilReset() throws {
        var timeline = recording()
        for t in stride(from: 0, to: 260, by: 2) {
            read(&timeline, Double(t), heat: .serious)
            read(&timeline, Double(t + 1))
        }
        XCTAssertEqual(timeline.episodes.count, 128)
        XCTAssertEqual(timeline.episodes.last?.onset.date, epoch + 4)
        let restored = try PerformanceTimeline(saved: timeline.encoded(), now: epoch + 260)
        XCTAssertEqual(restored.episodes.count, 128)
        var broken = PerformanceTimeline(saved: Data("invalid".utf8), now: epoch)
        XCTAssertTrue(broken.unreadable)
        XCTAssertFalse(broken.enabled)
        broken.reset(enabled: false, now: epoch)
        XCTAssertFalse(broken.unreadable)
    }
}
