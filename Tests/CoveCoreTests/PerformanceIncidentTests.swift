import XCTest
@testable import CoveCore

final class PerformanceIncidentTests: XCTestCase {
    private func report(_ tick: UInt64, previous: ProcessReport? = nil, start: UInt64 = 1,
                        busy: UInt64? = nil, memory: Int64 = 1_073_741_824) -> ProcessReport {
        let app = AppUsage(pid: 42, startSeconds: start, startMicros: 2, sampled: tick,
                           busy: busy ?? tick, residentBytes: memory)
        return ProcessReport(apps: [42: ("Example", nil)], samples: [42: app], previous: previous,
                             date: Date(timeIntervalSince1970: Double(tick))) { _ in nil }
    }

    func testSustainedSamplesCreateOneIncidentAndComparableEnding() throws {
        var log = PerformanceIncidents()
        var sample = report(0)
        for tick in stride(from: UInt64(4), through: 72, by: 4) {
            sample = report(tick, previous: sample)
            log.observe(sample, pressure: false, timeouts: [])
            XCTAssertEqual(log.active.count, tick < 64 ? 0 : 1)
        }
        let first = try XCTUnwrap(log.active.first)
        XCTAssertEqual(first.reason, .cpu)
        XCTAssertEqual(first.before.date.timeIntervalSince1970, 64)
        XCTAssertEqual(first.before.cpu, 1)
        XCTAssertTrue(log.recent.isEmpty)
        let idle = report(76, previous: sample, busy: 72, memory: 10)
        log.observe(idle, pressure: false, timeouts: [])
        XCTAssertTrue(log.active.isEmpty)
        XCTAssertEqual(log.recent.first?.id, first.id)
        XCTAssertEqual(log.recent.first?.after?.cpu, 0)
        XCTAssertEqual(log.recent.first?.after?.residentBytes, 10)
        log.recordComparison("Measured after exit", for: first.id)
        XCTAssertEqual(log.incident(first.id)?.comparison, "Measured after exit")
        log.clearRecent()
        XCTAssertNil(log.incident(first.id))
    }

    func testMemoryRequiresPressureAndTimeoutTakesPriority() throws {
        var log = PerformanceIncidents()
        var last = report(0)
        for tick in stride(from: UInt64(4), through: 64, by: 4) {
            last = report(tick, previous: last, busy: 0)
            log.observe(last, pressure: false, timeouts: [])
        }
        XCTAssertTrue(log.active.isEmpty)
        let pressure = report(68, previous: last, busy: 0)
        log.observe(pressure, pressure: true, timeouts: [])
        XCTAssertEqual(log.active.first?.reason, .memory)
        let hung = report(72, previous: pressure, busy: 0)
        log.observe(hung, pressure: true, timeouts: [try XCTUnwrap(hung.apps.first?.main.instance)])
        XCTAssertEqual(log.active.first?.reason, .timeout)
        XCTAssertEqual(log.recent.first?.reason, .memory)
        log.clearRecent()
        XCTAssertEqual(log.active.count, 1)
    }

    func testGapsAndPIDReuseNeverSupplyAfterSampleOrRedirectAlert() throws {
        var log = PerformanceIncidents()
        let first = report(1)
        let key = try XCTUnwrap(first.apps.first?.main.instance)
        log.observe(first, pressure: false, timeouts: [key])
        let issue = try XCTUnwrap(log.active.first)
        XCTAssertEqual(log.liveApp(for: issue.id, in: first)?.id, 42)
        log.observe(report(20), pressure: false, timeouts: [])
        XCTAssertNil(log.recent.first?.after)
        let replaced = report(24, start: 22)
        log.observe(replaced, pressure: false, timeouts: [key])
        XCTAssertTrue(log.active.isEmpty)
        XCTAssertNil(log.liveApp(for: issue.id, in: replaced))
    }

    func testBoundedEndedHistory() throws {
        var log = PerformanceIncidents()
        for tick in 1...50 {
            let report = report(UInt64(tick), start: UInt64(tick))
            log.observe(report, pressure: false, timeouts: [try XCTUnwrap(report.apps.first?.main.instance)])
        }
        XCTAssertEqual(log.recent.count, 40)
        XCTAssertEqual(log.recent.last?.before.date.timeIntervalSince1970, 10)
        XCTAssertTrue(log.recent.allSatisfy { $0.after == nil })
    }

    func testSilencesAreIndependentAndExpireAcrossRestarts() throws {
        let now = Date()
        var alerts = AppAlertPreferences()
        alerts.set("one", until: now + 3600, now: now)
        alerts.set("two", until: .distantFuture, now: now)
        var restored = try JSONDecoder().decode(AppAlertPreferences.self, from: JSONEncoder().encode(alerts))
        XCTAssertTrue(restored.isSilenced("one", at: now + 3599))
        XCTAssertFalse(restored.isSilenced("one", at: now + 3600))
        XCTAssertTrue(restored.isSilenced("two", at: now + 3600))
        restored.set("two", until: nil, now: now + 3600)
        XCTAssertTrue(restored.silenced.isEmpty)
    }

    func testInboxUsesEligibleIncidentsWithoutStoringAppIdentity() throws {
        var log = PerformanceIncidents()
        var inbox = AlertInbox()
        var prefs = AppAlertPreferences()
        var sample = report(0)
        for t in stride(from: UInt64(4), through: 64, by: 4) {
            sample = report(t, previous: sample)
            log.observe(sample, pressure: false, timeouts: [])
        }
        let key = "org.private.example"
        let instance = try XCTUnwrap(sample.apps.first?.main.instance)
        func observe() {
            let alerts = log.alerts(in: sample, preferences: prefs) { _ in key }
            inbox.observeApps(alerts.map(\.issue), at: sample.date)
        }
        XCTAssertTrue(log.alerts(in: sample, preferences: prefs) { _ in nil }.isEmpty)
        prefs.set(key, until: sample.date + 1, now: sample.date)
        observe()
        XCTAssertTrue(inbox.entries.isEmpty)
        sample = report(68, previous: sample)
        log.observe(sample, pressure: false, timeouts: [])
        observe()
        XCTAssertTrue(inbox.due(.appLoad, at: sample.date))
        sample = report(72, previous: sample)
        log.observe(sample, pressure: false, timeouts: [instance])
        observe()
        XCTAssertFalse(inbox.due(.appLoad, at: sample.date))
        XCTAssertTrue(inbox.due(.unresponsive, at: sample.date))
        let data = try JSONEncoder().encode(inbox)
        let text = String(decoding: data, as: UTF8.self)
        XCTAssertFalse(text.contains(key))
        XCTAssertFalse(text.contains("Example"))
        XCTAssertFalse(text.contains(instance))
        XCTAssertEqual(try JSONDecoder().decode(AlertInbox.self, from: data), inbox)
        let before = inbox
        sample = report(76, previous: sample)
        log.observe(sample, pressure: false, timeouts: [instance])
        observe()
        XCTAssertEqual(inbox, before)
        sample = report(80, previous: sample, start: 9)
        log.observe(sample, pressure: false, timeouts: [instance])
        observe()
        XCTAssertFalse(inbox.entries.contains(where: \.active))
    }

    func testNotificationDestinationsStayReviewOnly() {
        let id = UUID()
        XCTAssertEqual(HealthDestination(notification: "diskcove.appLoad.com.example", incident: id.uuidString), .app(id))
        XCTAssertEqual(HealthDestination(notification: "diskcove.appLoad.com.example", incident: "bad"), .app(nil))
        XCTAssertEqual(HealthDestination(notification: "diskcove.appLoad", incident: nil), .app(nil))
        for key in ["malware", "malwareUnavailable", "signatures"] {
            XCTAssertEqual(HealthDestination(notification: "diskcove." + key, incident: nil), .malware)
        }
        XCTAssertEqual(HealthDestination(notification: "diskcove.growth", incident: nil), .storage)
        XCTAssertEqual(HealthDestination(notification: "diskcove.versions", incident: nil), .updates)
        for key in ["deviceSpace", "deviceBattery"] {
            XCTAssertEqual(HealthDestination(notification: "diskcove." + key, incident: nil), .devices)
        }
        XCTAssertNil(HealthDestination(notification: "other.malware", incident: nil))
    }
}
