import XCTest
@testable import CoveCore

final class AppUsageTests: XCTestCase {
    func testRankingDistinguishesPendingSamplesFromZeroUsageAndChangesOrderByMetric() {
        func sample(_ bytes: Int64, _ ticks: UInt64) -> AppUsage {
            AppUsage(pid: 42, startSeconds: 10, startMicros: 20, sampled: 200, busy: ticks, residentBytes: bytes)
        }
        let old = AppUsage(pid: 42, startSeconds: 10, startMicros: 20, sampled: 100, busy: 50, residentBytes: 0)
        let idle = sample(400, 50)
        let busy = sample(100, 250)
        let cpu = AppUsage.Metric.cpu
        let memory = AppUsage.Metric.memory
        XCTAssertNil(cpu.value(for: busy, cpu: busy.cpu(since: nil)))
        XCTAssertNil(memory.value(for: nil, cpu: nil))
        XCTAssertNil(cpu.value(for: nil, cpu: 1))
        XCTAssertEqual(cpu.value(for: idle, cpu: idle.cpu(since: old)), 0)
        XCTAssertEqual(cpu.value(for: busy, cpu: busy.cpu(since: old)), 2)
        XCTAssertEqual(memory.value(for: idle, cpu: nil), 400)
        XCTAssertEqual(memory.value(for: busy, cpu: 2), 100)
    }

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
