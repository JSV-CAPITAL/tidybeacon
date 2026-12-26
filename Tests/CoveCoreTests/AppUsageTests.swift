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

    func testOnlyConfirmedBundleHelpersRollUpIntoTheApp() throws {
        let apps: ProcessReport.Applications = [42: ("Editor", "/Applications/Editor.app")]
        func report(_ tick: UInt64, after previous: ProcessReport?) -> ProcessReport {
            func item(_ pid: Int32, _ parent: Int32, start: UInt64) -> AppUsage {
                AppUsage(pid: pid, startSeconds: start, startMicros: 0, sampled: 10 * tick,
                         busy: tick, residentBytes: 100, parent: parent)
            }
            let samples = [
                item(42, 1, start: 10), item(43, 42, start: 11), item(44, 43, start: 12),
                item(45, 42, start: 12), item(46, 42, start: 9), item(47, 1, start: 12),
                item(48, 42, start: 12)
            ]
            return ProcessReport(apps: apps, samples: Dictionary(uniqueKeysWithValues: samples.map { ($0.pid, $0) }),
                                 previous: previous, date: Date(timeIntervalSince1970: Double(tick))) { pid in
                switch pid {
                case 45: "/Applications/Editor.app2/Contents/Helper"
                case 48: nil
                default: "/Applications/Editor.app/Contents/Helper"
                }
            }
        }
        let baseline = report(1, after: nil)
        XCTAssertNil(baseline.apps.first?.cpu)
        let current = report(2, after: baseline)
        let editor = try XCTUnwrap(current.apps.first)
        XCTAssertEqual(editor.helperCount, 2)
        XCTAssertEqual(editor.reading(.memory), 300)
        XCTAssertEqual(try XCTUnwrap(editor.reading(.cpu)), 0.3, accuracy: 0.0001)
        XCTAssertEqual(current.background.map(\.id).sorted(), [45, 46, 47, 48])
    }

    func testSustainedLoadRequiresContinuousSamplesAndSameAppInstance() {
        func report(_ second: UInt64, previous: ProcessReport?, start: UInt64 = 10, busy: UInt64? = nil) -> ProcessReport {
            let sample = AppUsage(pid: 42, startSeconds: start, startMicros: 0, sampled: second * 10,
                                  busy: busy ?? second * 8, residentBytes: 100)
            return ProcessReport(apps: [42: ("Busy", nil)], samples: [42: sample], previous: previous,
                                 date: Date(timeIntervalSince1970: Double(second))) { _ in nil }
        }
        var previous = report(0, previous: nil)
        for second in stride(from: 4, through: 60, by: 4) {
            previous = report(UInt64(second), previous: previous)
            XCTAssertEqual(previous.apps.first?.sustained, false)
        }
        let loaded = report(64, previous: previous)
        XCTAssertEqual(loaded.apps.first?.sustained, true)
        let recovered = report(68, previous: loaded, busy: 512)
        XCTAssertEqual(recovered.apps.first?.sustained, false)
        XCTAssertEqual(report(72, previous: recovered).apps.first?.sustained, false)
        XCTAssertNil(report(68, previous: loaded, start: 11).apps.first?.cpu)
        XCTAssertNil(report(80, previous: loaded).apps.first?.cpu)
        XCTAssertNil(report(60, previous: loaded).apps.first?.cpu)
    }

    func testResponseCheckConfirmsTimeoutAndDoesNotRetryUnsupportedChecks() {
        var probes = 0
        XCTAssertEqual(AppUsage.checkResponse { probes += 1; return .unavailable }, .unavailable)
        XCTAssertEqual(probes, 1)
        XCTAssertEqual(AppUsage.checkResponse { probes += 1; return probes == 2 ? .timeout : .responded }, .responded)
        XCTAssertEqual(probes, 3)
        XCTAssertEqual(AppUsage.checkResponse { probes += 1; return .timeout }, .timeout)
        XCTAssertEqual(probes, 5)
    }
}
