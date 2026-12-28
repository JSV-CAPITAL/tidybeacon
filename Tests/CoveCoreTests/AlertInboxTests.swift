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
        let finding = try XCTUnwrap(box.entries.first)
        box.acknowledge(finding)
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
