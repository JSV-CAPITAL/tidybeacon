import XCTest
import CoveCore

final class MaintenanceTests: XCTestCase {
    func testCadenceStartsAfterOptInAndHonorsDeferral() {
        let start = Date(timeIntervalSince1970: 10_000)
        let day = start + 86_400
        XCTAssertNil(Cadence.off.next(after: start))
        XCTAssertFalse(Cadence.daily.due(since: nil, now: day))
        XCTAssertFalse(Cadence.daily.due(since: start, now: day - 1))
        XCTAssertTrue(Cadence.daily.due(since: start, now: day))
        XCTAssertFalse(Cadence.daily.due(since: start, now: day, retryAfter: day + 600))
        XCTAssertTrue(Cadence.daily.due(since: start, now: day + 600, retryAfter: day + 600))
        XCTAssertEqual(Cadence.weekly.next(after: start), start + 7 * 86_400)
        XCTAssertEqual(Cadence.monthly.next(after: start), start + 30 * 86_400)
    }

    func testBatteryHealthIsOptionalAndRejectsInvalidReadings() throws {
        func parse(_ fields: [String: Any]) throws -> BatteryHealth? {
            BatteryHealth(profile: try JSONSerialization.data(withJSONObject:
                ["SPPowerDataType": [["sppower_battery_health_info": fields]]]))
        }
        let health = try XCTUnwrap(parse(["sppower_battery_health": "Good", "sppower_battery_cycle_count": 63,
                                         "sppower_battery_health_maximum_capacity": "92%"]))
        XCTAssertEqual(health.cycles, 63)
        XCTAssertEqual(health.condition, "Good")
        XCTAssertEqual(health.capacity, 92)
        XCTAssertNil(try parse(["sppower_battery_cycle_count": -1, "sppower_battery_health_maximum_capacity": "125%"]))
        XCTAssertNil(BatteryHealth(profile: Data("{}".utf8)))
    }
}
