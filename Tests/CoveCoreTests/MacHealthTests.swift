import Foundation
import XCTest
@testable import CoveCore

final class MacHealthTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_000_000)
    private let volume = UUID()

    private func item(_ signal: MacHealth.Signal, _ state: MacHealth.State, age: TimeInterval = 0) -> MacHealth.Item {
        .init(signal, state, at: now - age, evidence: "Reading", guidance: "Explanation", action: "Review")
    }

    private func readings(_ offset: Double, gb: Int64? = 40, cpu: Double? = 0.2,
                          alerts: Set<HealthSignal> = [], heat: ProcessInfo.ThermalState = .nominal,
                          pressure: CarePerformance.Pressure = .normal) -> [MacHealth.Item] {
        MacHealth.live(alerts: alerts, cpu: cpu, heat: heat, pressure: pressure, sampleDate: now + offset,
                       free: gb.map { $0 * 1_000_000_000 }, diskDate: now + offset, reserve: .init(20))
    }

    func testActionPriorityIsConsistentRegardlessOfSourceOrder() {
        let inputs = [item(.updates, .review), item(.storage, .review), item(.malware, .urgent),
                      MacHealth.drive([.verified, .failing], at: now), item(.thermal, .urgent)]
        let result = MacHealth(inputs, at: now)
        XCTAssertEqual(result.actions.map(\.id), [.drive, .malware, .thermal, .storage, .updates])
        XCTAssertEqual(result.headline, MacHealth(Array(inputs.reversed()), at: now).headline)
        XCTAssertTrue(result.headline.contains("Startup drive"))
        XCTAssertTrue(result.actions.allSatisfy { !$0.guidance.isEmpty && !$0.action.isEmpty && !$0.evidence.isEmpty })
    }

    func testOptionalOffAndMissingDataDoNotBecomeGoodOrBadReadings() {
        let live = readings(0)
        let disabled = [item(.updates, .off), item(.protection, .off), item(.integrity, .optional)]
        let limited = [item(.battery, .unknown), item(.drive, .partial)]
        let result = MacHealth(live + disabled + limited, at: now)
        XCTAssertEqual(result.headline, MacHealth(live, at: now).headline)
        XCTAssertTrue(result.actions.isEmpty)
        XCTAssertEqual(MacHealth(disabled + limited, at: now).headline, "Awaiting readings")
        XCTAssertEqual(MacHealth.drive([.unsupported], at: now).state, .unknown)
        XCTAssertEqual(MacHealth.drive([.verified, .unknown], at: now).state, .partial)
        XCTAssertEqual(MacHealth.battery(nil, at: now).state, .unknown)
    }

    func testOnlyFreshEvidenceSupportsCurrentActions() {
        let result = MacHealth([item(.storage, .review, age: 46), item(.updates, .review, age: 86_401),
                                item(.memory, .urgent, age: -1), item(.cpu, .review, age: 11),
                                item(.integrity, .review, age: 86_400)], at: now)
        XCTAssertEqual(result.actions.map(\.id), [.integrity])
        XCTAssertEqual(result.items.filter { $0.state == .stale }.count, 3)
        XCTAssertEqual(result.items.first { $0.id == .memory }?.state, .unknown)
    }

    func testPendingMalwareRetainsDetectionTimeAcrossUnrelatedPasses() throws {
        let old = now - 86_401
        XCTAssertNil(MacHealth.pendingMalware([], helperCount: 0, lastFlaggedAt: now, at: now))
        for reading in [MacHealth.pendingMalware([old], helperCount: 0, lastFlaggedAt: now, at: now),
                        MacHealth.pendingMalware([], helperCount: 1, lastFlaggedAt: old, at: now)] {
            let item = try XCTUnwrap(reading)
            XCTAssertEqual(item.observed, old)
            XCTAssertEqual(item.state, .stale)
            XCTAssertTrue(item.evidence.contains("Pending"))
            XCTAssertTrue(MacHealth([item], at: now).actions.isEmpty)
        }
        let current = try XCTUnwrap(MacHealth.pendingMalware([old, now - 3], helperCount: 1,
                                                            lastFlaggedAt: now - 1, at: now))
        XCTAssertEqual(current.observed, now - 1)
        XCTAssertEqual(current.state, .urgent)
        XCTAssertEqual(MacHealth.pendingMalware([], helperCount: 1, lastFlaggedAt: nil, at: now)?.state, .unknown)
        XCTAssertEqual(MacHealth.pendingMalware([now + 1], helperCount: 0, lastFlaggedAt: nil, at: now)?.state, .unknown)
    }

    func testSystemWatchOwnsCPUThresholdAndRecoveryRequiresComparableReadings() {
        var changes = MacHealth.Changes()
        let spike = readings(0, cpu: 0.99)
        XCTAssertTrue(MacHealth(spike, at: now).actions.isEmpty)
        let busy = readings(0, gb: 12, cpu: 0.95, alerts: [.cpu, .storage], heat: .critical, pressure: .warning)
        changes.observe(busy, reserve: .init(20), volume: volume, at: now)
        let clear = readings(3)
        changes.observe(clear, reserve: .init(20), volume: volume, at: now + 3)
        let result = MacHealth(clear, at: now + 3, changes: changes)
        XCTAssertEqual(Set(result.improvements.map(\.id)), [.thermal, .memory, .cpu, .storage])
        XCTAssertTrue(result.improvements.allSatisfy { $0.before != $0.after })
        XCTAssertTrue(MacHealth(readings(904), at: now + 904, changes: changes).improvements.isEmpty)
        changes.observe(busy, reserve: .init(20), volume: volume, at: now + 4)
        XCTAssertTrue(MacHealth(busy, at: now + 4, changes: changes).improvements.isEmpty)
    }

    func testNoImprovementOnLostObservationsClockGapsOrChangedDisk() {
        let warning = readings(0, gb: 10, cpu: 0.92, alerts: [.storage, .cpu], pressure: .critical)
        var lost = MacHealth.Changes()
        lost.observe(warning, reserve: .init(20), volume: volume, at: now)
        lost.observe(readings(2, gb: nil, cpu: nil, pressure: .unknown), reserve: .init(20), volume: volume, at: now + 2)
        lost.observe(readings(4), reserve: .init(20), volume: volume, at: now + 4)
        XCTAssertTrue(MacHealth(readings(4), at: now + 4, changes: lost).improvements.isEmpty)
        for seconds in [0.0, -1, 60] {
            var tracker = MacHealth.Changes()
            tracker.observe(warning, reserve: .init(20), volume: volume, at: now)
            let later = readings(seconds)
            tracker.observe(later, reserve: .init(20), volume: volume, at: now + seconds)
            XCTAssertTrue(MacHealth(later, at: now + seconds, changes: tracker).improvements.isEmpty)
        }
        for (limit, source) in [(20, UUID() as UUID?), (20, nil), (5, volume)] {
            var tracker = MacHealth.Changes()
            tracker.observe(warning, reserve: .init(20), volume: volume, at: now)
            tracker.observe(readings(2), reserve: .init(limit), volume: source, at: now + 2)
            let result = MacHealth(readings(2), at: now + 2, changes: tracker)
            XCTAssertFalse(result.improvements.contains { $0.id == .storage })
        }
    }

    func testBatteryHealthUsesConditionInsteadOfChargeOrCycleCount() throws {
        let raw = Data(#"{"SPPowerDataType":[{"sppower_battery_health_info":{"sppower_battery_health":"Service Recommended","sppower_battery_cycle_count":20}}]}"#.utf8)
        let reading = MacHealth.battery(try XCTUnwrap(BatteryHealth(profile: raw)), at: now)
        XCTAssertEqual(reading.state, .review)
        XCTAssertTrue(reading.evidence.contains("Service Recommended"))
    }
}
