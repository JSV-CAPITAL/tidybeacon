import XCTest
@testable import CoveCore

final class HealthTests: XCTestCase {
    private var watch = HealthWatch()
    private let start = Date(timeIntervalSince1970: 100_000)

    private func sample(_ seconds: TimeInterval, gb: Int64? = 50, limit: Int = 20, cpu: Double? = 0.5,
                        heat: ProcessInfo.ThermalState = .nominal, pressure: Bool = false) {
        watch.sample(at: start + seconds, freeBytes: gb.map { $0 * 1_000_000_000 }, reserve: .init(limit),
                     cpu: cpu, thermal: heat, memoryWarning: pressure)
    }

    func testThresholdChangeAndRecoveryMargin() {
        sample(0, gb: 20)
        XCTAssertTrue(watch.active.isEmpty)
        sample(2, gb: 19)
        sample(4, gb: 21)
        XCTAssertEqual(watch.active[.storage], start + 2)
        sample(6, gb: 22)
        XCTAssertTrue(watch.active.isEmpty)
        sample(8, gb: 20, limit: 60)
        XCTAssertNotNil(watch.active[.storage])
        sample(10, gb: 20, limit: 20)
        XCTAssertTrue(watch.active.isEmpty)
        sample(12, gb: nil)
        XCTAssertTrue(watch.active.isEmpty)
    }

    func testCPUAlertsOnlyAfterSustainedLoadAndResetsOnGaps() {
        for second in stride(from: 0.0, through: 58, by: 2) { sample(second, cpu: 0.91) }
        XCTAssertTrue(watch.active.isEmpty)
        sample(60, cpu: 0.90)
        sample(62, cpu: 0.86)
        XCTAssertEqual(watch.active[.cpu], start + 60)
        sample(64, cpu: 0.80)
        XCTAssertTrue(watch.active.isEmpty)
        sample(66, cpu: 1)
        sample(130, cpu: 1)
        XCTAssertTrue(watch.active.isEmpty)
        for second in stride(from: 132.0, through: 188, by: 2) { sample(second, cpu: 1) }
        sample(190, cpu: nil)
        sample(192, cpu: 0.99)
        XCTAssertTrue(watch.active.isEmpty)
    }

    func testNotificationsWaitForSnoozeAndDeduplicateAcrossRecoveryAndRestart() {
        let end = start + 3600
        sample(0, heat: .serious, pressure: true)
        XCTAssertTrue(watch.notices(at: start, pausedUntil: end, lastSent: [:]).isEmpty)
        sample(3600, heat: .critical, pressure: true)
        XCTAssertEqual(watch.notices(at: end, pausedUntil: end, lastSent: [:]), [.thermal, .memory])
        watch.didPost([.thermal, .memory])
        XCTAssertTrue(watch.notices(at: end + 3601, pausedUntil: end, lastSent: [:]).isEmpty)
        sample(7202, heat: .fair)
        XCTAssertTrue(watch.active.isEmpty)
        sample(7204, heat: .serious)
        XCTAssertEqual(watch.notices(at: start + 7204, pausedUntil: end, lastSent: [:]), [.thermal])
        watch = HealthWatch()
        sample(7206, heat: .critical, pressure: true)
        let sent = [HealthSignal.thermal.rawValue: start + 7204]
        XCTAssertEqual(watch.notices(at: start + 7206, pausedUntil: end, lastSent: sent), [.memory])
        watch.didPost([.memory])
        XCTAssertEqual(watch.notices(at: start + 10804, pausedUntil: end, lastSent: sent), [.thermal])
    }

    func testPendingAlertsWaitForSuccessfulPostAndRespectClockRollback() {
        sample(0, gb: 3)
        let sent = [HealthSignal.storage.rawValue: start]
        XCTAssertTrue(watch.notices(at: start - 60, pausedUntil: .distantPast, lastSent: sent).isEmpty)
        XCTAssertEqual(watch.notices(at: start + 3600, pausedUntil: .distantPast, lastSent: sent), [.storage])
        // Snoozing or denying permission before delivery leaves the alert eligible.
        XCTAssertTrue(watch.notices(at: start + 3602, pausedUntil: start + 7200, lastSent: sent).isEmpty)
        XCTAssertEqual(watch.notices(at: start + 7200, pausedUntil: .distantPast, lastSent: sent), [.storage])
        watch.didPost([.storage])
        XCTAssertTrue(watch.notices(at: start + 14400, pausedUntil: .distantPast, lastSent: sent).isEmpty)
    }
}
