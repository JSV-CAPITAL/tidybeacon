import XCTest
@testable import CoveCore

final class PerformanceHistoryTests: XCTestCase {
    private typealias History = PerformanceHistory
    private let editor = History.App(bundleID: "org.example.editor", version: "1.0")
    private let noon = Calendar.current.startOfDay(for: Date()) + 43_200

    private func sample(at date: Date, previous: ProcessReport? = nil, tick: UInt64 = 0,
                        start: UInt64 = 1, busy: Bool = true) -> ProcessReport {
        let main = AppUsage(pid: 123, startSeconds: start, startMicros: 7, sampled: tick + 1,
                            busy: busy ? tick : 0, residentBytes: 1_073_741_824,
                            disk: (start, busy ? tick * 10_485_760 : 0))
        return ProcessReport(apps: [123: ("Editor", "/Applications/Editor.app")], samples: [123: main],
                             previous: previous, date: date) { _ in nil }
    }

    private func minute(at date: Date, busy: Bool = true) -> ProcessReport {
        var report = sample(at: date, busy: busy)
        for tick in stride(from: UInt64(4), through: 64, by: 4) {
            report = sample(at: date + Double(tick), previous: report, tick: tick, busy: busy)
        }
        return report
    }

    func testOptInClearAndDisableDoNotBackfillOrAffectLiveIncidents() throws {
        let load = minute(at: noon)
        let key = try XCTUnwrap(load.apps.first?.main.instance)
        var history = History(now: noon)
        let apps = [key: editor]
        XCTAssertFalse(history.observe(load, apps: apps, pressure: true, timeouts: [key: load.date]))
        XCTAssertNil(try history.archive())
        history.reset(enabled: true, now: load.date)
        XCTAssertFalse(history.observe(load, apps: apps, pressure: true, timeouts: [key: noon]))
        let later = minute(at: load.date)
        XCTAssertTrue(history.observe(later, apps: apps, pressure: true, timeouts: [:]))
        var incidents = PerformanceIncidents()
        incidents.observe(later, pressure: true, timeouts: [])
        history.reset(enabled: true, now: later.date)
        XCTAssertTrue(history.isEmpty)
        XCTAssertFalse(history.observe(later, apps: apps, pressure: true, timeouts: [:]))
        XCTAssertTrue(History(saved: try history.archive(), now: later.date).enabled)
        XCTAssertEqual(incidents.active.first?.reason, .memory)
        history.reset(enabled: false, now: later.date)
        XCTAssertNil(try history.archive())
        XCTAssertFalse(history.enabled)
    }

    func testDayFlagsAcrossRestartsAndVersions() throws {
        var history = History(now: noon)
        history.reset(enabled: true, now: noon)
        let first = minute(at: noon)
        let key = try XCTUnwrap(first.apps.first?.main.instance)
        XCTAssertTrue(history.observe(first, apps: [key: editor], pressure: false, timeouts: [:]))
        XCTAssertFalse(history.observe(first, apps: [key: editor], pressure: false, timeouts: [:]))
        let initial = try XCTUnwrap(history.summaries.first)
        XCTAssertEqual(initial.days(.cpu), 1)
        XCTAssertEqual(initial.days(.memory), 0)
        XCTAssertEqual(initial.days(.writes), 1)
        XCTAssertTrue(history.observe(first, apps: [key: editor], pressure: true, timeouts: [key: first.date]))
        let data = try XCTUnwrap(history.archive())
        let text = String(decoding: data, as: UTF8.self)
        for excluded in [key, "pid", "Applications", "residentBytes", "checked", "writesPerSecond"] {
            XCTAssertFalse(text.contains(excluded))
        }
        history = History(saved: data, now: first.date)
        XCTAssertFalse(history.observe(minute(at: first.date), apps: [key: editor], pressure: true, timeouts: [:]))
        let second = minute(at: noon + 86_400)
        XCTAssertTrue(history.observe(second, apps: [key: editor], pressure: false, timeouts: [:]))
        let update = History.App(bundleID: editor.bundleID, version: "2.0")
        XCTAssertTrue(history.observe(minute(at: second.date, busy: false), apps: [key: update], pressure: false, timeouts: [:]))
        let third = minute(at: noon + 2 * 86_400, busy: false)
        XCTAssertTrue(history.observe(third, apps: [key: update], pressure: false, timeouts: [:]))
        let summary = try XCTUnwrap(history.summaries.first)
        XCTAssertEqual(summary.days(), 3)
        XCTAssertEqual(summary.days(.timeout), 1)
        XCTAssertEqual(summary.days(.memory), 1)
        XCTAssertEqual(summary.days(.cpu), 2)
        XCTAssertEqual(summary.days(.writes), 2)
        XCTAssertEqual(summary.versions, ["2.0", "1.0"])
        XCTAssertEqual(summary.days(.cpu, version: "2.0"), 0)
        XCTAssertEqual(summary.days(version: "2.0"), 2)
    }

    func testGapsPIDReuseAndUnknownAppsCannotBorrowEvidence() throws {
        var history = History(now: noon)
        history.reset(enabled: true, now: noon)
        let first = minute(at: noon)
        let key = try XCTUnwrap(first.apps.first?.main.instance)
        let reused = sample(at: first.date + 4, previous: first, tick: 68, start: 2)
        XCTAssertFalse(history.observe(reused, apps: [key: editor], pressure: true, timeouts: [key: first.date]))
        let gap = sample(at: first.date + 14, previous: first, tick: 78)
        XCTAssertFalse(history.observe(gap, apps: [key: editor], pressure: true, timeouts: [key: noon - 10]))
        XCTAssertFalse(history.observe(first, apps: [:], pressure: true, timeouts: [:]))
        let invalid = History.App(bundleID: editor.bundleID, version: "/path")
        XCTAssertFalse(history.observe(first, apps: [key: invalid], pressure: true, timeouts: [:]))
        XCTAssertTrue(history.isEmpty)
        XCTAssertTrue(history.observe(gap, apps: [key: editor], pressure: false, timeouts: [key: gap.date]))
        let summary = try XCTUnwrap(history.summaries.first)
        XCTAssertEqual(summary.mostFrequent, .timeout)
        XCTAssertEqual(summary.days(.cpu), 0)
        XCTAssertEqual(summary.days(.writes), 0)
    }

    func testTimeoutIsNotCountedAgainAfterMidnight() throws {
        let midnight = Calendar.current.startOfDay(for: noon)
        var history = History()
        history.reset(enabled: true, now: midnight - 60)
        let first = sample(at: midnight - 3)
        let key = try XCTUnwrap(first.apps.first?.main.instance)
        let next = sample(at: midnight + 1, previous: first, tick: 4)
        XCTAssertTrue(history.observe(first, apps: [key: editor], pressure: false, timeouts: [key: first.date]))
        XCTAssertFalse(history.observe(next, apps: [key: editor], pressure: false, timeouts: [key: first.date]))
        XCTAssertEqual(history.summaries.first?.days(.timeout), 1)
    }

    func testVersionRequiresMatchingExecutableAndPredatesLaunch() throws {
        let home = try fixture()
        let apps = Applications(home: home, applications: home)
        let bundle = home.appending(path: "Editor.app")
        let contents = bundle.appending(path: "Contents")
        try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
        let info = try PropertyListSerialization.data(fromPropertyList: [
            "CFBundleIdentifier": editor.bundleID, "CFBundleExecutable": "Editor",
            "CFBundleShortVersionString": editor.version
        ], format: .binary, options: 0)
        try info.write(to: contents.appending(path: "Info.plist"))
        let executable = contents.appending(path: "MacOS/Editor").path
        let current = try XCTUnwrap(sample(at: noon, start: UInt64(Date.now.timeIntervalSince1970) + 1).apps.first)
        XCTAssertEqual(History.identify(current, bundle: bundle.path, apps: apps, executable: executable), editor)
        XCTAssertNil(History.identify(current, bundle: bundle.path, apps: apps, executable: executable + "-helper"))
        let old = try XCTUnwrap(sample(at: noon, start: 1).apps.first)
        XCTAssertNil(History.identify(old, bundle: bundle.path, apps: apps, executable: executable))
    }

    func testExpiryDuringUseAtRelaunchAndOnClockRollback() throws {
        var history = History(now: noon)
        history.reset(enabled: true, now: noon)
        for day in 0...6 {
            let report = minute(at: noon + Double(day * 86_400))
            let key = try XCTUnwrap(report.apps.first?.main.instance)
            XCTAssertTrue(history.observe(report, apps: [key: editor], pressure: true, timeouts: [:]))
        }
        XCTAssertEqual(history.summaries.first?.days(.memory), 7)
        let data = try XCTUnwrap(history.archive())
        let week = noon + 7 * 86_400
        XCTAssertTrue(history.expire(at: week))
        XCTAssertEqual(history.summaries.first?.days(), 6)
        XCTAssertEqual(History(saved: data, now: week).summaries.first?.days(), 6)
        XCTAssertTrue(History(saved: data, now: week + 7 * 86_400).isEmpty)
        XCTAssertTrue(History(saved: data, now: noon - 86_400).isEmpty)
        let bad = History(saved: Data("corrupt".utf8), now: noon)
        XCTAssertFalse(bad.enabled)
        XCTAssertTrue(bad.unreadable)
        XCTAssertTrue(bad.isEmpty)
    }
}
