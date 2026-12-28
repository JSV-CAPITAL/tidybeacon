import Foundation
import XCTest
@testable import CoveCore

final class RapidStorageTests: XCTestCase {
    private func warning(at date: Date) throws -> StorageTrend.Pace.Warning {
        var pace = StorageTrend.Pace()
        let target = StorageReserve(60, binary: true)
        let volume = UUID()
        for index in 0...3 {
            let point = StorageTrend.Point(available: target.bytes + Int64(8 - index) * 500_000_000,
                                           total: 500_000_000_000, date: date + Double(index - 3) * 20)
            pace.observe(point, volume: volume, reserve: target)
        }
        return try XCTUnwrap(pace.warning)
    }

    func testRapidLossTriggersBelowDailyThresholdAndRespectsSharedCooldown() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let rapid = try warning(at: now)
        XCTAssertLessThan(rapid.drop, 10_000_000_000)
        var checks = StorageSpikeChecks()
        XCTAssertFalse(checks.begin(spike: false, rapid: true, ready: false, now: now))
        XCTAssertTrue(checks.begin(spike: false, rapid: true, ready: true, now: now))
        checks.finish(complete: true)
        XCTAssertFalse(checks.begin(spike: true, rapid: true, ready: true, now: now + 1))
        XCTAssertFalse(checks.begin(spike: true, rapid: false, ready: true, now: now + 10))
        XCTAssertFalse(checks.begin(spike: true, rapid: true, ready: true, now: now + 899))
        XCTAssertTrue(checks.begin(spike: true, rapid: true, ready: true, now: now + 900))
        checks.finish(complete: true)
        XCTAssertFalse(checks.begin(spike: true, rapid: true, ready: true, now: now + 5000))
    }

    func testSummariesSurviveRestartExpireAndClearWithoutChangingHourlyHistory() async throws {
        let home = try fixture()
        let support = home.appending(path: "Library/Application Support")
        try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let sample = try XCTUnwrap(StorageTrend.Point(available: 90_000_000_000, total: 500_000_000_000, date: start))
        _ = try await StorageTrendStore(home: home).update(point: sample, watching: [], now: start)
        let writer = StorageTrendStore(home: home)
        for i in 1...9 {
            let now = start + Double(i * 900)
            let check = StorageTrend.RapidCheck(try warning(at: now))
            _ = try await writer.update(point: nil, watching: [], now: now, rapidCheck: check)
        }
        let end = start + 8100
        let reopened = StorageTrendStore(home: home)
        let history = try await reopened.update(point: nil, watching: [], now: end)
        let checks = history.recentRapidChecks(at: end)
        XCTAssertEqual(checks.count, 8)
        XCTAssertEqual(checks.first?.date, end)
        XCTAssertEqual(checks.first?.before, 68_424_509_440)
        XCTAssertEqual(checks.first?.after, 66_924_509_440)
        XCTAssertTrue(history.recentRapidChecks(at: end + 604_801).isEmpty)
        let cleared = try await reopened.update(point: nil, watching: [], now: end, clearRapidChecks: true)
        XCTAssertTrue(cleared.recentRapidChecks(at: end).isEmpty)
        XCTAssertEqual(cleared.points.first?.free, sample.free)
        _ = try await reopened.update(point: nil, watching: [], now: end, rapidCheck: .init(try warning(at: end)))
        _ = try await reopened.update(point: nil, watching: [], now: end + 604_801)
        let text = try String(contentsOf: support.appending(path: "DiskCove/StorageTrends.json"), encoding: .utf8)
        XCTAssertFalse(text.contains("rapidChecks"))
    }

    func testAutomaticEvidenceDoesNotRecordFolderNamesOrExpandScope() async throws {
        let home = try fixture()
        try FileManager.default.createDirectory(at: home.appending(path: "Library/Application Support"), withIntermediateDirectories: true)
        let folder = TrackedFolder.custom("Confidential")
        let root = folder.location(in: home)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let stamp = try XCTUnwrap(directoryInfo(root))
        let now = Date()
        let baseline = StorageTrend.Measurement(folder: folder, date: now - 3600, bytes: 0, root: Stamp(stamp))
        var history = StorageTrend()
        XCTAssertTrue(history.record(nil, watching: [folder], measured: [baseline], now: now))
        try Data(repeating: 1, count: 8192).write(to: root.appending(path: "PrivateDocument"))
        let report = try StorageInvestigation(home: home, ignoring: .init(), watching: [folder, .runs],
                                              history: history, since: now - 86_400, automatic: true)
        let trigger = try warning(at: now)
        let check = StorageTrend.RapidCheck(trigger, report: report)
        XCTAssertEqual(check.compared, 1)
        XCTAssertEqual(check.largest?.area, .custom)
        XCTAssertEqual(check.largest?.from, baseline.date)
        XCTAssertTrue(report.items.allSatisfy { $0.reviewBytes == nil })
        XCTAssertEqual(report.unavailable, [.runs])
        let encoded = String(decoding: try JSONEncoder().encode(check), as: UTF8.self)
        for secret in ["Confidential", "PrivateDocument", home.path, trigger.volume.uuidString] {
            XCTAssertFalse(encoded.contains(secret))
        }
        let store = StorageTrendStore(home: home)
        _ = try await store.update(point: nil, watching: [folder], measured: [baseline], rapidCheck: .init(trigger))
        let final = try await store.update(point: nil, watching: [folder], rapidCheck: check)
        XCTAssertEqual(final.recentRapidChecks().count, 1)
        XCTAssertEqual(final.recentRapidChecks().first?.compared, 1)
        let cleared = try await store.update(point: nil, watching: [folder], clearRapidChecks: true)
        XCTAssertEqual(cleared.measurements.count, 1)
    }
}
