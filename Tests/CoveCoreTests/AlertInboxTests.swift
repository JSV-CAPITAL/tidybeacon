import Foundation
import XCTest
@testable import CoveCore

final class AlertInboxTests: XCTestCase {
    private func fixtureHelper() throws -> (BackgroundProtection, URL) {
        let home = try fixture()
        try FileManager.default.createDirectory(at: home.appending(path: "Library/Application Support"),
                                                withIntermediateDirectories: true)
        return (BackgroundProtection(home: home), home)
    }

    private func check(_ helper: BackgroundProtection, _ home: URL) throws {
        let prefs: [String: Any] = ["healthStorageGB": 30, "malwareDownloads": true,
                                    "downloadsAnchor": Date.distantPast]
        try helper.check(preferences: prefs, now: .now, freeBytes: 1_000_000_000, thermal: .critical,
                         scanner: MalwareScanner(home: home, bin: home.appending(path: "absent"))) { history, _ in
            XCTFail("No integrity consent")
            return history
        }
    }

    func testUpgradeSealsLegacyInboxAndRefusesNewerWriters() throws {
        struct Legacy: Codable {
            var mode = BackgroundProtection.Mode.enabled
            var inbox: AlertInbox
            var partialIntegrity = false
        }
        let (helper, home) = try fixtureHelper()
        let file = SupportFile(home: home, filename: "BackgroundProtection.json")
        var box = AlertInbox()
        let now = Date.now
        box.afterQuit = true
        for kind in [AlertInbox.Kind.cpu, .rapidStorage, .updates, .storage] {
            box.observe(kind, active: true, helper: kind == .storage, at: now - 5)
            let entry = try XCTUnwrap(box.entries.first { $0.kind == kind })
            if kind == .cpu || kind == .storage { box.acknowledge(entry) }
            else { box.snooze(entry, at: now) }
        }
        let legacy = try JSONEncoder().encode(Legacy(inbox: box))
        let original = try file.write(legacy, replacing: nil)
        do {
            let writer = try XCTUnwrap(InstanceLock(at: home.appending(path: "Library/Application Support/org.diskcove.app.helper-state.lock")))
            try withExtendedLifetime(writer) {
                XCTAssertThrowsError(try helper.prepareForApp())
                XCTAssertEqual(try file.read().data, legacy)
            }
        }
        try helper.prepareForApp()
        let upgraded = try file.read()
        XCTAssertNotEqual(upgraded.stamp, original)
        XCTAssertThrowsError(try JSONDecoder().decode(Legacy.self, from: XCTUnwrap(upgraded.data)))
        XCTAssertThrowsError(try file.write(legacy, replacing: original))
        try helper.prepareForApp()
        XCTAssertEqual(try file.read().stamp, upgraded.stamp)
        XCTAssertEqual(try helper.inbox(), box)
        XCTAssertEqual(helper.mode, .enabled)
        XCTAssertFalse(try XCTUnwrap(helper.inbox()).warnOnDiskLoss)
        try check(helper, home)
        XCTAssertEqual(helper.status?.compatible, true)
        let saved = try XCTUnwrap(BackgroundProtection(home: home).inbox())
        for entry in box.entries { XCTAssertTrue(saved.entries.contains(entry)) }
        let future = Data(#"{"revision":99,"state":{},"mode":"enabled","partialIntegrity":false}"#.utf8)
        _ = try file.write(future, replacing: file.read().stamp)
        XCTAssertThrowsError(try helper.prepareForApp()) {
            XCTAssertTrue($0 is BackgroundProtection.ProtocolError)
        }
        XCTAssertEqual(helper.mode, .off)
        XCTAssertThrowsError(try helper.setMode(.enabled))
        try check(helper, home)
        XCTAssertEqual(try file.read().data, future)
    }

    func testDiskLossRequiresComparableReadingsAndResetsOnPause() throws {
        let (helper, home) = try fixtureHelper()
        try helper.setMode(.enabled)
        var box = AlertInbox()
        box.warnOnDiskLoss = true
        try helper.saveInbox(box, replacing: nil)
        let scanner = MalwareScanner(home: home, bin: home.appending(path: "absent"))
        let gib: Int64 = 1_073_741_824
        let volume = UUID()
        var date = Date.now
        func sample(_ free: Int64, gap: Double = 900, id: UUID? = nil, total: Int64 = 500,
                    reserve: Int = 60) throws -> Bool? {
            date += gap
            try helper.check(preferences: ["healthStorageGiB": reserve], now: date, freeBytes: free * gib,
                             volume: id ?? volume, totalBytes: total * gib, thermal: .nominal, scanner: scanner) {
                _, _ in XCTFail(); return .init()
            }
            return helper.status?.disk?.warning
        }
        XCTAssertNil(try sample(200))
        XCTAssertNil(try sample(190, gap: 1801))
        XCTAssertNil(try sample(180, gap: 599))
        XCTAssertNil(try sample(170, gap: -900))
        XCTAssertNil(try sample(160, id: UUID()))
        XCTAssertNil(try sample(150))
        XCTAssertNil(try sample(140, total: 501))
        XCTAssertNil(try sample(130))
        XCTAssertNil(try sample(120, reserve: 50))
        XCTAssertNil(try sample(110))
        XCTAssertEqual(try sample(108, gap: 1800), false)
        XCTAssertEqual(try sample(107), false)
        XCTAssertTrue(try XCTUnwrap(helper.inbox()).entries.isEmpty)
        try helper.setMode(.paused)
        XCTAssertNil(helper.status?.disk)
        try helper.setMode(.enabled)
        XCTAssertNil(try sample(95))
        XCTAssertEqual(try sample(90), true)
        XCTAssertNil(try sample(80, gap: 3600))
        XCTAssertTrue(try XCTUnwrap(helper.inbox()?.entries.first).active)
        XCTAssertEqual(try sample(85), false)
        XCTAssertFalse(try XCTUnwrap(helper.inbox()?.entries.first).active)
        XCTAssertNil(try sample(81, total: 0))
        XCTAssertEqual(helper.status?.incomplete, true)
        try helper.setMode(.off)
        XCTAssertFalse(try XCTUnwrap(helper.inbox()).warnOnDiskLoss)
    }

    @MainActor
    func testDiskLossConsentReserveAndSimulatedBackgroundDelivery() async throws {
        let (helper, home) = try fixtureHelper()
        let gib: Int64 = 1_073_741_824
        let volume = UUID()
        let now = Date.now
        let scanner = MalwareScanner(home: home, bin: home.appending(path: "absent"))
        let prefs: [String: Any] = ["healthStorageGiB": 60, "healthNotifications": true]
        func sample(_ date: Date, _ free: Int64) throws {
            try helper.check(preferences: prefs, now: date, freeBytes: free * gib, volume: volume, totalBytes: 500 * gib,
                             thermal: .nominal, scanner: scanner) { _, _ in XCTFail(); return .init() }
        }
        var box = AlertInbox()
        box.warnOnDiskLoss = true
        XCTAssertThrowsError(try helper.saveInbox(box, replacing: nil))
        try helper.setMode(.enabled)
        try helper.saveInbox(AlertInbox(), replacing: nil)
        try sample(now - 1800, 70)
        XCTAssertNil(helper.status?.disk)
        try helper.saveInbox(box, replacing: AlertInbox())
        try sample(now - 900, 64)
        XCTAssertNil(helper.status?.disk?.warning)
        try sample(now, 61)
        XCTAssertEqual(helper.status?.disk?.warning, true)
        XCTAssertEqual(helper.status?.lowSpace, false)
        XCTAssertEqual(helper.status?.disk?.drop, 3 * gib)
        let local = try XCTUnwrap(helper.inbox())
        XCTAssertEqual(local.entries.map(\.kind), [.backgroundLoss])
        var sent = 0
        func deliver() async throws {
            try await helper.deliverAlerts(since: now - 1, preferences: { prefs }, authorized: { true }) { sent += 1 }
        }
        try await deliver()
        XCTAssertEqual(sent, 0)
        box = local
        box.afterQuit = true
        try helper.saveInbox(box, replacing: local)
        try await deliver()
        try await deliver()
        XCTAssertEqual(sent, 1)
        try sample(now + 900, 58)
        XCTAssertEqual(helper.status?.lowSpace, true)
        let urgent = try XCTUnwrap(helper.inbox()?.entries.first { $0.kind == .backgroundLoss })
        XCTAssertEqual(urgent.urgentAt, now + 900)
        let raw = try String(contentsOf: home.appending(path: "Library/Application Support/DiskCove/BackgroundProtection.json"),
                             encoding: .utf8)
        XCTAssertFalse(raw.contains(volume.uuidString))
        XCTAssertFalse(raw.contains(home.path))
        let stored = try XCTUnwrap(helper.inbox())
        box = stored
        box.warnOnDiskLoss = false
        try helper.saveInbox(box, replacing: stored)
        XCTAssertNil(helper.status?.disk)
        try helper.setMode(.off)
        XCTAssertFalse(try XCTUnwrap(helper.inbox()).afterQuit)
    }

    @MainActor func testUpdateSummariesStayLocalAndTheHelperDoesNotSendThem() async throws {
        let (helper, home) = try fixtureHelper()
        let start = Date()
        try helper.setMode(.enabled)
        try check(helper, home)
        var box = AlertInbox()
        box.afterQuit = true
        let earlier = start - 7200
        box.observe(.updates, active: true, helper: false, at: earlier)
        box.snooze(try XCTUnwrap(box.entries.first), at: earlier)
        XCTAssertFalse(box.due(.updates, at: earlier + 1))
        box.acknowledge(try XCTUnwrap(box.entries.first))
        box.observe(.updates, active: true, helper: false, at: earlier + 3601)
        XCTAssertFalse(box.due(.updates))
        box.observe(.updates, active: true, helper: false, at: earlier + 3602, newOffer: true)
        XCTAssertEqual(box.entries.count, 1)
        XCTAssertTrue(box.due(.updates))
        for kind in [AlertInbox.Kind.cpu, .memory, .rapidStorage, .growth, .appLoad, .unresponsive] {
            box.observe(kind, active: true, helper: false, at: earlier + 3603)
        }
        struct Legacy: Codable { let entries: [AlertInbox.Entry]; let afterQuit, deliveryFailed: Bool }
        let legacy = try JSONDecoder().decode(Legacy.self, from: JSONEncoder().encode(box))
        XCTAssertTrue(legacy.entries.isEmpty)
        XCTAssertTrue(try JSONDecoder().decode(AlertInbox.self, from: JSONEncoder().encode(legacy)).afterQuit)
        try helper.saveInbox(box, replacing: nil)
        try await helper.deliverAlerts(since: start, preferences: { ["healthNotifications": true] }, authorized: {
            XCTFail("Update alerts belong to the running app")
            return true
        }) { XCTFail("The helper must not deliver app update alerts") }
        XCTAssertEqual(try helper.inbox(), box)
        try check(helper, home)
        let rewritten = try XCTUnwrap(helper.inbox())
        XCTAssertEqual(rewritten.entries.filter { !$0.fromHelper }, box.entries)
        XCTAssertEqual(Set(rewritten.entries.filter(\.fromHelper).map(\.kind)), [.storage, .thermal, .coverage])
        let oldReader = try JSONDecoder().decode(Legacy.self, from: JSONEncoder().encode(rewritten))
        XCTAssertEqual(oldReader.entries, rewritten.entries.filter(\.fromHelper))
    }

    func testLiveEscalationReopensReviewOnceWithoutRepeatingNotificationsOrBreakingSnooze() throws {
        var inbox = AlertInbox()
        let start = Date()
        func sample(_ seconds: TimeInterval, _ pressure: CarePerformance.Pressure, _ cpu: Double?) {
            let date = start + seconds
            let readings = MacHealth.live(alerts: cpu == 1 ? [.cpu] : [], cpu: cpu, heat: .nominal,
                                          pressure: pressure, sampleDate: date, free: nil, diskDate: nil, reserve: .init(60))
            inbox.observeHealth(readings, rapid: nil, growth: nil, at: date)
        }
        sample(0, .warning, 1)
        let memory = AlertInbox.Kind(HealthSignal.memory)
        let cpu = AlertInbox.Kind(HealthSignal.cpu)
        XCTAssertEqual(Set(inbox.entries.map(\.kind)), [memory, cpu])
        inbox.sent([memory], at: start)
        inbox.acknowledge(try XCTUnwrap(inbox.entries.first { $0.kind == memory }))
        inbox.snooze(try XCTUnwrap(inbox.entries.first { $0.kind == cpu }), at: start)
        let first = inbox
        sample(1, .unknown, nil)
        XCTAssertEqual(inbox, first)
        sample(2, .critical, 1)
        let escalated = try XCTUnwrap(inbox.entries.first)
        XCTAssertEqual(escalated.kind, memory)
        XCTAssertEqual(escalated.urgentAt, start + 2)
        XCTAssertTrue(escalated.pending(at: start + 3))
        XCTAssertFalse(inbox.due(memory, at: start + 3601))
        XCTAssertFalse(inbox.due(cpu, at: start + 3))
        inbox.acknowledge(escalated)
        sample(4, .warning, 1)
        sample(5, .critical, 1)
        XCTAssertTrue(try XCTUnwrap(inbox.entries.first).acknowledged)
        sample(6, .normal, 0.5)
        XCTAssertTrue(inbox.entries.allSatisfy { !$0.active && $0.endedAt == start + 6 })
        sample(5, .critical, 1)
        XCTAssertFalse(inbox.entries.contains(where: \.active))
        sample(7, .warning, 1)
        XCTAssertEqual(inbox.entries.count, 2)
        XCTAssertTrue(inbox.entries.allSatisfy { $0.active && $0.urgentAt == nil && !$0.acknowledged })
        XCTAssertTrue(inbox.due(cpu, at: start + 3600))
    }

    func testEpisodesSnoozeAcknowledgementAndFutureFindings() throws {
        let now = Date()
        var box = AlertInbox()
        box.observe(.thermal, active: true, helper: true, at: now)
        box.observe(.thermal, active: true, helper: false, at: now + 60)
        XCTAssertEqual(box.entries.count, 1)
        let first = try XCTUnwrap(box.entries.first)
        box.snooze(first, at: now)
        XCTAssertFalse(box.due(.thermal, at: now + 3599))
        XCTAssertTrue(box.due(.thermal, at: now + 3600))
        box.sent([.thermal], at: now + 3600)
        XCTAssertFalse(box.due(.thermal, at: now + 8000))
        box.observe(.thermal, active: false, helper: true, at: now + 3601)
        box.observe(.thermal, active: true, helper: false, at: now + 3602)
        XCTAssertFalse(box.due(.thermal, at: now + 7199))
        XCTAssertTrue(box.due(.thermal, at: now + 7200))
        box.observe(.malware, active: true, helper: true, at: now)
        // An older helper finding can arrive after a more recent thermal reading.
        XCTAssertEqual(box.entries.map(\.kind), [.thermal, .malware])
        let finding = try XCTUnwrap(box.entries.first { $0.kind == .malware })
        box.acknowledge(finding)
        XCTAssertTrue(box.due(.thermal, at: now + 7200))
        box.observe(.malware, active: true, helper: true, at: now)
        XCTAssertFalse(box.due(.malware, at: now + 7200))
        box.observe(.malware, active: true, helper: false, at: now + 10)
        box.acknowledge(finding)
        XCTAssertTrue(box.due(.malware, at: now + 11))
        XCTAssertEqual(box.entries.count, 2)
        XCTAssertEqual(HealthDestination(notification: "diskcove.inbox", incident: nil), .inbox)
        XCTAssertNil(HealthDestination(notification: "diskcove.inbox.extra", incident: nil))
    }

    @MainActor
    func testHelperRequiresConsentAndSuccessfulDeliveryDeduplicates() async throws {
        let (helper, home) = try fixtureHelper()
        let start = Date()
        var box = AlertInbox()
        box.afterQuit = true
        XCTAssertThrowsError(try helper.saveInbox(box, replacing: nil))
        try helper.setMode(.enabled)
        try check(helper, home)
        XCTAssertNil(try helper.inbox())
        try helper.saveInbox(AlertInbox(), replacing: nil)
        try check(helper, home)
        let kept = try XCTUnwrap(helper.inbox())
        XCTAssertEqual(Set(kept.entries.map(\.kind)), [.coverage, .storage, .thermal])
        XCTAssertTrue(kept.entries.allSatisfy(\.fromHelper))
        XCTAssertFalse(String(decoding: try JSONEncoder().encode(kept), as: UTF8.self).contains(home.path))
        var preferences: [String: Any] = ["healthNotifications": true]
        var sent = 0
        var requests = 0
        func deliver(_ allow: Bool) async throws {
            try await helper.deliverAlerts(since: start, preferences: { preferences },
                                           authorized: { requests += 1; return allow },
                                           send: { sent += 1 })
        }
        try await deliver(true)
        XCTAssertEqual(requests, 0)
        var opted = kept
        opted.afterQuit = true
        try helper.saveInbox(opted, replacing: kept)
        preferences["healthNotifications"] = false
        try await deliver(true)
        preferences = ["healthNotifications": true, "healthPausedUntil": Date.distantFuture]
        try await deliver(true)
        XCTAssertEqual(requests, 0)
        preferences = ["healthNotifications": true]
        try await deliver(false)
        XCTAssertEqual(sent, 0)
        XCTAssertTrue(try XCTUnwrap(helper.inbox()).deliveryFailed)
        try await deliver(true)
        try check(helper, home)
        try await deliver(true)
        XCTAssertEqual(sent, 1)
        let loaded = try XCTUnwrap(BackgroundProtection(home: home).inbox())
        XCTAssertFalse(loaded.deliveryFailed)
        XCTAssertFalse(loaded.due(.thermal))
        XCTAssertThrowsError(try helper.saveInbox(nil, replacing: kept))
        try helper.setMode(.off)
        XCTAssertFalse(try XCTUnwrap(helper.inbox()).afterQuit)
        try helper.saveInbox(nil, replacing: helper.inbox())
        XCTAssertNil(try helper.inbox())
    }

    @MainActor
    func testFailedDeliveryAndRevocationWhileWaitingForPermission() async throws {
        let (helper, home) = try fixtureHelper()
        let start = Date()
        try helper.setMode(.enabled)
        var box = AlertInbox()
        box.afterQuit = true
        try helper.saveInbox(box, replacing: nil)
        try check(helper, home)
        let prefs = ["healthNotifications": true]
        try await helper.deliverAlerts(since: start, preferences: { prefs }, authorized: { true }) {
            throw CocoaError(.featureUnsupported)
        }
        let saved = try XCTUnwrap(helper.inbox())
        XCTAssertTrue(saved.deliveryFailed)
        XCTAssertTrue(saved.due(.storage))
        try await helper.deliverAlerts(since: start, preferences: { prefs }, authorized: {
            do { try helper.setMode(.paused) } catch { XCTFail("Couldn't pause") }
            return true
        }) { XCTFail("Revoked consent must prevent submission") }
        XCTAssertEqual(helper.mode, .paused)
        XCTAssertEqual(try helper.inbox(), saved)
    }

    func testAcknowledgingInboxDoesNotResolveOrEraseCoverage() throws {
        let (helper, home) = try fixtureHelper()
        try helper.setMode(.enabled)
        try helper.saveInbox(AlertInbox(), replacing: nil)
        try check(helper, home)
        let first = try XCTUnwrap(helper.inbox())
        var edited = first
        edited.acknowledge(try XCTUnwrap(first.entries.first { $0.kind == .coverage }))
        edited.snooze(try XCTUnwrap(first.entries.first { $0.kind == .storage }))
        try helper.saveInbox(edited, replacing: first)
        try check(helper, home)
        let repeated = try XCTUnwrap(helper.inbox())
        XCTAssertFalse(repeated.due(.storage))
        XCTAssertFalse(repeated.due(.coverage))
        XCTAssertTrue(repeated.due(.thermal))
        try helper.saveInbox(nil, replacing: repeated)
        XCTAssertTrue(try XCTUnwrap(helper.status).engineUnavailable)
        XCTAssertTrue(try XCTUnwrap(helper.status).incomplete)
    }
}
