import XCTest
@testable import CoveCore

final class AppUsageTests: XCTestCase {
    func testCPUUsesOneCoreAsTheUnitAndRejectsReusedProcessIDs() {
        func reading(_ time: UInt64, _ ticks: UInt64, pid: Int32 = 42, start: UInt64 = 20) -> AppUsage {
            AppUsage(pid: pid, startSeconds: 10, startMicros: start, sampled: time, busy: ticks, residentBytes: 100)
        }
        let baseline = reading(100, 50)
        XCTAssertEqual(reading(200, 200).cpu(since: baseline), 1.5)
        XCTAssertEqual(reading(150, 50).cpu(since: baseline), 0)
        XCTAssertNil(baseline.cpu(since: nil))
        XCTAssertNil(baseline.cpu(since: baseline))
        XCTAssertNil(reading(200, 49).cpu(since: baseline))
        XCTAssertNil(reading(200, 200, start: 21).cpu(since: baseline))
        XCTAssertNil(reading(200, 200, pid: 43).cpu(since: baseline))
    }

    func testQuitIsRestrictedToThirdPartyAppsInKnownLocations() {
        let location = URL(fileURLWithPath: "/Applications/Example.app")
        XCTAssertTrue(AppUsage.allowsQuit(bundleID: "org.example.editor", location: location))
        XCTAssertFalse(AppUsage.allowsQuit(bundleID: "COM.Apple.Finder", location: location))
        XCTAssertFalse(AppUsage.allowsQuit(bundleID: "org.diskcove.app", location: location))
        XCTAssertFalse(AppUsage.allowsQuit(bundleID: nil, location: location))
        XCTAssertFalse(AppUsage.allowsQuit(bundleID: "org.example.helper",
                                           location: location.appending(path: "Contents/Helper.app")))
    }
}
