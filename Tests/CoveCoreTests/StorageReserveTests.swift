import Foundation
import XCTest
@testable import CoveCore

final class StorageReserveTests: XCTestCase {
    private let start = Date(timeIntervalSince1970: 1_800_000_000)
    private let volume = UUID()
    private let reserve = StorageReserve(60, binary: true)
    private let gb: Int64 = 1_000_000_000

    private func point(_ seconds: Int, _ freeGB: Int64, capacity: Int64 = 500) -> StorageTrend.Point? {
        .init(available: freeGB * gb, total: capacity * gb, date: start + Double(seconds))
    }

    private func pace(_ values: [Int64]) -> StorageTrend.Pace {
        var pace = StorageTrend.Pace()
        for (index, value) in values.enumerated() {
            pace.observe(point(index * 20, value), volume: volume, reserve: reserve)
        }
        return pace
    }

    func testBinaryReserveKeepsDecimalSettingsAndUsesExactBytesForPlannerAndAlerts() {
        let legacy = StorageReserve(preferences: ["healthStorageGB": 60])
        XCTAssertEqual(legacy.bytes, 60 * gb)
        XCTAssertEqual(StorageReserve(preferences: ["healthStorageGB": 60, "healthStorageGiB": 60]), reserve)
        XCTAssertEqual(StorageReserve(preferences: ["healthStorageGB": 60, "healthStorageGiB": -1]), legacy)
        XCTAssertEqual(reserve.bytes, 64_424_509_440)
        XCTAssertEqual(reserve.label, "60 GiB")
        XCTAssertEqual(reserve.shortfall(free: 60 * gb, total: 500 * gb), 4_425_000_000)
        XCTAssertEqual(reserve.shortfall(free: reserve.bytes - 1, total: 500 * gb), 1_000_000)
        XCTAssertNil(reserve.shortfall(free: reserve.bytes, total: 500 * gb))
        XCTAssertNil(reserve.shortfall(free: 0, total: 50 * gb))

        var watch = HealthWatch()
        func check(_ free: Int64, _ target: StorageReserve) -> Bool {
            watch.sample(at: start, freeBytes: free, reserve: target, cpu: nil, thermal: .nominal, memoryWarning: false)
            return watch.active[.storage] != nil
        }
        XCTAssertFalse(check(reserve.bytes, reserve))
        XCTAssertTrue(check(reserve.bytes - 1, reserve))
        XCTAssertTrue(check(reserve.recovery - 1, reserve))
        XCTAssertFalse(check(reserve.recovery, reserve))
        XCTAssertTrue(check(61 * gb, reserve))
        XCTAssertFalse(check(61 * gb, legacy))
    }

    func testReservePlanTracksObservedGapWithConcurrentWritesAndExactBinaryBoundary() throws {
        func reading(_ bytes: Int64) -> StorageTrend.Point? {
            .init(available: bytes, total: 500 * gb, date: start + 70)
        }
        let live = try XCTUnwrap(pace([100, 99, 98, 97]).warning)
        let now = start + 70
        let first = try XCTUnwrap(reserve.recoveryGoal(at: reading(96 * gb), volume: volume, live: live, now: now))
        XCTAssertEqual(first.targetFree, 100 * gb)
        XCTAssertNil(reserve.recoveryGoal(at: reading(96 * gb), volume: UUID(), live: live, now: now))
        XCTAssertNil(reserve.recoveryGoal(at: reading(96 * gb), volume: volume, live: live, now: now + 46))
        XCTAssertNil(reserve.recoveryGoal(at: reading(101 * gb), volume: volume, live: live, now: now))
        let below = try XCTUnwrap(reserve.recoveryGoal(at: reading(reserve.bytes - 1), volume: volume, live: live, now: now))
        XCTAssertEqual(below.amount, 1)
        XCTAssertEqual(below.remaining(at: reading(reserve.bytes - gb), volume: volume), gb)
        XCTAssertEqual(below.remaining(at: reading(reserve.bytes), volume: volume), 0)
        XCTAssertNil(below.remaining(at: reading(reserve.bytes), volume: UUID()))
        XCTAssertNil(reserve.recoveryGoal(at: reading(reserve.bytes), volume: volume, now: now))
    }

    func testSustainedLossOffersMeasuredAmountOnlyOnCurrentVolume() throws {
        var rapid = pace([100, 99, 98, 97])
        let warning = try XCTUnwrap(rapid.warning)
        XCTAssertEqual(warning.bytesPerMinute, 3 * gb)
        XCTAssertEqual(warning.drop, 3 * gb)
        XCTAssertEqual(warning.secondsToReserve, 651.51, accuracy: 0.01)
        XCTAssertTrue(warning.estimate.contains("60 GiB"))
        XCTAssertEqual(warning.restoreAmount(at: point(70, 96), volume: volume), 4 * gb)
        XCTAssertNil(warning.restoreAmount(at: point(70, 96), volume: UUID()))
        XCTAssertNil(warning.restoreAmount(at: point(70, 96, capacity: 501), volume: volume))
        XCTAssertNil(warning.restoreAmount(at: point(70, 63), volume: volume))
        XCTAssertNil(warning.restoreAmount(at: point(110, 96), volume: volume))
        rapid.observe(point(61, 97), volume: volume, reserve: reserve)
        XCTAssertEqual(rapid.warning?.date, warning.date)
        rapid.observe(point(80, 98), volume: volume, reserve: reserve)
        XCTAssertNil(rapid.warning)
        XCTAssertEqual(HealthDestination(notification: "diskcove.rapidStorage", incident: nil), .storage)
    }

    func testSingleDropSlowWritesAndDistantCrossingsDoNotWarn() {
        XCTAssertNil(pace([100, 99, 98]).warning)
        XCTAssertNil(pace([120, 120, 120, 70]).warning)
        XCTAssertNil(pace([100, 99, 98, 98]).warning)
        XCTAssertNil(pace([300, 299, 298, 297]).warning)
        var slow = StorageTrend.Pace()
        for index in 0...3 {
            let value = StorageTrend.Point(available: 65 * gb - Int64(index) * 20_000_000, total: 500 * gb,
                                           date: start + Double(index * 20))
            slow.observe(value, volume: volume, reserve: reserve)
        }
        XCTAssertNil(slow.warning)
    }

    func testInboxSeparatesRapidLossAndGrowthAndRejectsStaleDiskReadings() throws {
        var inbox = AlertInbox()
        var rapid = pace([114, 113, 112, 111])
        func observe(_ seconds: TimeInterval, free: Int64, growth: Bool?, delay: TimeInterval = 0) {
            let date = start + seconds
            let readings = MacHealth.live(alerts: [], cpu: nil, heat: nil, pressure: .unknown, sampleDate: nil,
                                          free: free * gb, diskDate: date, reserve: reserve)
            inbox.observeHealth(readings, rapid: rapid.warning, growth: growth, at: date + delay)
        }
        observe(60, free: 111, growth: true)
        XCTAssertEqual(Set(inbox.entries.map(\.kind)), [.growth, .rapidStorage])
        let first = try XCTUnwrap(inbox.entries.first { $0.kind == .rapidStorage })
        XCTAssertNil(first.urgentAt)
        inbox.snooze(first, at: start + 60)
        for tick in 1...2 {
            rapid.observe(point(60 + tick * 20, Int64(111 - tick)), volume: volume, reserve: reserve)
        }
        observe(100, free: 109, growth: true)
        XCTAssertEqual(inbox.entries.first?.urgentAt, start + 100)
        XCTAssertFalse(inbox.due(.rapidStorage, at: start + 100))
        rapid.observe(nil, volume: nil, reserve: reserve)
        observe(120, free: 115, growth: nil)
        observe(140, free: 115, growth: false, delay: 46)
        XCTAssertTrue(inbox.entries.allSatisfy(\.active))
        observe(200, free: 115, growth: true)
        XCTAssertTrue(inbox.due(.growth, at: start + 200))
        XCTAssertEqual(inbox.entries.first?.endedAt, start + 200)
    }

    func testAdaptiveForecastIsSeparateFromUrgentWarning() throws {
        var sample = StorageTrend.Pace()
        let target = StorageReserve(60, binary: true)
        for i in 0...6 {
            let reading = StorageTrend.Point(available: target.bytes + 15 * gb - Int64(i) * 20_000_000,
                                             total: 500 * gb, date: start + Double(10*i))
            sample.observe(reading, volume: volume, reserve: target)
        }
        XCTAssertEqual(try XCTUnwrap(sample.forecast).secondsToReserve, 7440, accuracy: 0.1)
        XCTAssertNil(sample.warning)
        XCTAssertEqual(sample.sampleInterval, 4)
        sample.observe(point(64, 100), volume: volume, reserve: target)
        XCTAssertNil(sample.forecast)
        XCTAssertEqual(sample.sampleInterval, 10)
    }

    func testGapsUnavailableReadingsAndConfigurationChangesBreakTheWindow() {
        let baseline = pace([100, 99, 98, 97])
        for (reading, source, target) in [
            (point(80, 96), UUID() as UUID?, reserve),
            (point(80, 96), nil, reserve),
            (point(80, 96), volume, StorageReserve(60)),
            (point(80, 96, capacity: 501), volume, reserve),
            (point(110, 96), volume, reserve),
            (point(45, 96), volume, reserve),
            (point(80, 64), volume, reserve),
            (nil, volume, reserve)
        ] {
            var sample = baseline
            sample.observe(reading, volume: source, reserve: target)
            XCTAssertNil(sample.warning)
            sample.observe(point(120, 95), volume: volume, reserve: reserve)
            XCTAssertNil(sample.warning)
        }
    }
}
