import Foundation
import XCTest
@testable import CoveCore

final class ProtectionCoverageTests: XCTestCase {
    func testInterruptedChecksSurviveRestartWithoutLosingLastCompletion() throws {
        let now = Date.now
        var history = ProtectionCoverage()
        history.record(.quick, .complete, checked: 4, at: now)
        history.record(.quick, .interrupted, at: now + 1)
        let restored = try JSONDecoder().decode(ProtectionCoverage.self, from: JSONEncoder().encode(history))
        XCTAssertEqual(restored.entries(at: now + 2).first?.outcome, .interrupted)
        XCTAssertEqual(restored.entries(at: now + 2).first?.lastSuccess, now)
        XCTAssertTrue(restored.entries(at: now - 1).isEmpty)
        history.record(.quick, .access, at: now + 3)
        XCTAssertEqual(history.entries(at: now + 4).first?.outcome, .access)
        XCTAssertEqual(history.entries(at: now + 4).first?.lastSuccess, now)
        for offset in 5...60 { history.record(.downloads, .complete, at: now + Double(offset)) }
        let recent = history.entries(at: now + 60)
        XCTAssertEqual(recent.count, 12)
        XCTAssertEqual(recent.first { $0.target == .quick }?.lastSuccess, now)
        XCTAssertTrue(history.entries(at: now + 32 * 86_400).isEmpty)
        history.record(.quick, .failed, at: now + 32 * 86_400)
        XCTAssertNil(history.entries(at: now + 32 * 86_400).first?.lastSuccess)
    }

    func testUnavailableEngineAndStaleSignaturesNeverCountAsCompletion() {
        typealias Outcome = ProtectionCoverage.Outcome
        XCTAssertEqual(Outcome.engineIssue(installed: false, signatures: .current(.now)), .missing)
        XCTAssertEqual(Outcome.engineIssue(installed: true, signatures: .stale(.now)), .stale)
        XCTAssertEqual(Outcome.engineIssue(installed: true, signatures: .invalid), .signatures)
        XCTAssertEqual(Outcome.engineIssue(installed: true, signatures: .inaccessible), .access)
        XCTAssertNil(Outcome.engineIssue(installed: true, signatures: .current(.now)))
        let partial = MalwareReport(scope: .quick, checked: 1, skipCounts: [.inaccessible: 1], truncated: false,
                                    engineWarning: false, retriesUnfinished: false, accessIssue: true, findings: [])
        XCTAssertEqual(Outcome(partial), .access)
        XCTAssertFalse(Outcome(partial).isComplete)
    }

    func testHelperCoverageDiagnosticsPreserveIndependentScopesAndConsent() throws {
        let home = try fixture()
        try FileManager.default.createDirectory(at: home.appending(path: "Library/Application Support"), withIntermediateDirectories: true)
        let helper = BackgroundProtection(home: home)
        try helper.clearCoverage()
        XCTAssertEqual(helper.mode, .off)
        try helper.setMode(.enabled)
        let now = Date.now
        let settings: [String: Any] = ["malwareDownloads": true, "downloadsAnchor": now,
                                       "malwareApps": true, "appsAnchor": now + 1, "monitorIntegrity": true]
        try helper.check(preferences: settings, now: now, freeBytes: 123, thermal: .nominal,
                         scanner: MalwareScanner(home: home, bin: home)) { history, _ in history }
        let entries = try XCTUnwrap(helper.status?.coverage?.entries(at: now))
        XCTAssertEqual(entries.first { $0.target == .downloads }?.outcome, .missing)
        XCTAssertEqual(entries.first { $0.target == .applications }?.outcome, .clock)
        XCTAssertEqual(entries.first { $0.target == .integrity }?.outcome, .comparison)
        XCTAssertTrue(entries.allSatisfy { $0.lastSuccess == nil })
        try helper.clearCoverage()
        XCTAssertNil(helper.status?.coverage)
        XCTAssertEqual(helper.status?.freeBytes, 123)
        XCTAssertEqual(helper.mode, .enabled)
    }
}
