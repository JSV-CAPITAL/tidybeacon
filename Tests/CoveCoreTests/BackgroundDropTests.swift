import Foundation
import XCTest
@testable import CoveCore

final class BackgroundDropTests: XCTestCase {
    private let volume = UUID()
    private let gib: Int64 = 1_073_741_824
    private let start = Date.now - 86_400
    private func prepare(history: Bool = true) throws -> URL {
        let home = try fixture()
        try FileManager.default.createDirectory(at: home.appending(path: "Library/Application Support"),
                                                withIntermediateDirectories: true)
        let helper = BackgroundProtection(home: home)
        try helper.setMode(.enabled)
        var box = AlertInbox()
        box.warnOnDiskLoss = true
        box.keepDiskHistory = history
        try helper.saveInbox(box, replacing: nil)
        return home
    }

    private func sample(_ home: URL, _ step: Int, _ free: Int64, disk: UUID? = nil, reserve: Int = 60) throws {
        let scanner = MalwareScanner(home: home, bin: home.appending(path: "absent"))
        try BackgroundProtection(home: home).check(preferences: ["healthStorageGiB": reserve],
            now: start + Double(step * 900), freeBytes: free * gib, volume: disk ?? volume,
            totalBytes: 500 * gib, thermal: .nominal, scanner: scanner) { _, _ in
                XCTFail("Unexpected protection check")
                return .init()
            }
    }

    func testSeparateConsentClearAndFreshBaseline() throws {
        let home = try prepare(history: false)
        let helper = BackgroundProtection(home: home)
        try sample(home, 0, 100)
        try sample(home, 1, 95)
        XCTAssertEqual(helper.status?.disk?.warning, true)
        XCTAssertEqual(helper.status?.diskHistory().count, 0)
        var inbox = try XCTUnwrap(helper.inbox())
        inbox.keepDiskHistory = true
        try helper.saveInbox(inbox, replacing: helper.inbox())
        try sample(home, 2, 90)
        XCTAssertEqual(helper.status?.diskHistory().count, 0)
        try sample(home, 3, 86)
        XCTAssertEqual(helper.status?.diskHistory().first?.event.start.free, 90 * gib)
        let original = try helper.inbox()
        try helper.clearDiskHistory()
        XCTAssertEqual(try helper.inbox(), original)
        XCTAssertEqual(helper.status?.disk?.warning, true)
        try sample(home, 4, 81)
        XCTAssertEqual(helper.status?.diskHistory().count, 0)
        try sample(home, 5, 78)
        XCTAssertEqual(helper.status?.diskHistory().first?.event.start.free, 81 * gib)
        inbox = try XCTUnwrap(helper.inbox())
        inbox.warnOnDiskLoss = false
        try helper.saveInbox(inbox, replacing: helper.inbox())
        XCTAssertFalse(inbox.keepDiskHistory)
        XCTAssertNil(helper.status?.oldestLoss)
        inbox.keepDiskHistory = true
        XCTAssertThrowsError(try helper.saveInbox(inbox, replacing: helper.inbox()))
    }

    func testOriginalAlertSurvivesFlatReadingsWithMeasuredLowAndCurrentReserve() throws {
        let home = try prepare()
        let helper = BackgroundProtection(home: home)
        for (step, free) in [Int64(95), 75, 45, 45, 52].enumerated() { try sample(home, step, free) }
        let alert = try XCTUnwrap(helper.inbox()?.entries.first { $0.kind == .backgroundLoss })
        XCTAssertFalse(alert.active)
        XCTAssertEqual(helper.status?.disk?.drop, 0)
        let drop = try XCTUnwrap(helper.status?.diskHistory().first { $0.warningDate == alert.date })
        XCTAssertEqual(drop.event.loss, 50 * gib)
        XCTAssertEqual(drop.event.low.date, start + 1800)
        XCTAssertEqual(drop.event.last.free, 52 * gib)
        let point = try XCTUnwrap(StorageTrend.Point(available: 57 * gib, total: 500 * gib))
        XCTAssertTrue(drop.matches(point, volume: volume))
        XCTAssertFalse(drop.matches(point, volume: UUID()))
        XCTAssertFalse(drop.matches(point, volume: volume, now: point.date + 46))
        XCTAssertEqual(StorageReserve(60, binary: true).shortfall(free: point.free, total: point.total), 3_222_000_000)
        var history = StorageTrend()
        let downloads = TrackedFolder.downloads
        let root = downloads.location(in: home)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let stamp = Stamp(try XCTUnwrap(directoryInfo(root)))
        func report() -> StorageTimeline.Breakdown {
            .init(drop.event, history: history, watching: [downloads], excluding: [], home: home)
        }
        XCTAssertNil(report().unexplained)
        for (date, size) in [(drop.id, gib), (drop.event.low.date, 11 * gib)] {
            let reading = StorageTrend.Measurement(folder: downloads, date: date, bytes: size, root: stamp)
            _ = history.record(nil, watching: [downloads], measured: [reading], now: date,
                               preserving: [drop.id, drop.event.low.date])
        }
        XCTAssertEqual(report().net, 10 * gib)
        XCTAssertEqual(report().unexplained, 40 * gib)
        try sample(home, 5, 97)
        XCTAssertEqual(helper.status?.diskHistory().first?.event.status, .recovered)
        let file = SupportFile(home: home, filename: "BackgroundProtection.json")
        let json = String(decoding: try XCTUnwrap(file.read().data), as: UTF8.self)
        XCTAssertFalse(json.contains(home.path))
        XCTAssertFalse(json.contains(volume.uuidString))
        try helper.prepareForApp(now: start + 604_800)
        XCTAssertNil(helper.status?.oldestLoss)
        XCTAssertTrue(try XCTUnwrap(helper.inbox()).entries.contains(alert))
    }

    func testGapsPauseVolumeAndReserveBoundaries() throws {
        let home = try prepare()
        let helper = BackgroundProtection(home: home)
        try sample(home, 0, 160)
        try sample(home, 1, 100)
        try sample(home, 5, 200)
        XCTAssertEqual(helper.status?.diskHistory().first?.event.status, .interrupted)
        XCTAssertEqual(helper.status?.diskHistory().first?.event.last.free, 100 * gib)
        try sample(home, 6, 190)
        XCTAssertEqual(try helper.inbox()?.entries.first(where: { $0.kind == .backgroundLoss })?.date,
                       helper.status?.diskHistory().first?.warningDate)
        try sample(home, 7, 105, disk: UUID())
        try sample(home, 8, 95)
        try sample(home, 9, 80, reserve: 50)
        XCTAssertEqual(helper.status?.diskHistory().map(\.event.loss), [10 * gib, 60 * gib])
        try sample(home, 10, 60, reserve: 50)
        try helper.setMode(.paused)
        XCTAssertEqual(helper.status?.diskHistory().map(\.event.status), [.interrupted, .interrupted, .interrupted])
        try helper.setMode(.off)
        XCTAssertNil(helper.status?.oldestLoss)
        XCTAssertFalse(try XCTUnwrap(helper.inbox()).keepDiskHistory)
    }

    func testBoundedHistoryAndUpgradeFromPriorEnvelope() throws {
        let home = try prepare(history: false)
        let helper = BackgroundProtection(home: home)
        let file = SupportFile(home: home, filename: "BackgroundProtection.json")
        try sample(home, 0, 90)
        try sample(home, 1, 80)
        var box = try XCTUnwrap(helper.inbox())
        box.acknowledge(try XCTUnwrap(box.entries.first))
        try helper.saveInbox(box, replacing: helper.inbox())
        let current = try file.read()
        var record = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(current.data)) as? [String: Any])
        record["revision"] = 2
        _ = try file.write(JSONSerialization.data(withJSONObject: record), replacing: current.stamp)
        try helper.prepareForApp()
        XCTAssertEqual(try helper.inbox(), box)
        let next = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(file.read().data)) as? [String: Any])
        XCTAssertEqual(next["revision"] as? Int, 3)
        box.keepDiskHistory = true
        try helper.saveInbox(box, replacing: helper.inbox())
        for step in 2...69 { try sample(home, step, step.isMultiple(of: 2) ? 90 : 80) }
        let history = try XCTUnwrap(helper.status?.diskHistory())
        XCTAssertEqual(history.count, 32)
        XCTAssertEqual(history.last?.id, start + 6 * 900)
        XCTAssertEqual(history.first?.warningDate, start + 69 * 900)
    }
}
