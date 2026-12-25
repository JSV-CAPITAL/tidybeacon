import Foundation
import XCTest
@testable import CoveCore

final class AppTriageTests: XCTestCase {
    private func install(_ name: String, in root: URL, size: Int = 4096) throws -> URL {
        let url = root.appending(path: "\(name).app", directoryHint: .isDirectory)
        let binary = url.appending(path: "Contents/MacOS/test")
        try FileManager.default.createDirectory(at: binary.deletingLastPathComponent(), withIntermediateDirectories: true)
        let data = try PropertyListSerialization.data(fromPropertyList: [
            "CFBundlePackageType": "APPL", "CFBundleIdentifier": "org.example.\(name)", "CFBundleExecutable": "test"
        ], format: .binary, options: 0)
        try data.write(to: url.appending(path: "Contents/Info.plist"))
        try Data(repeating: 7, count: size).write(to: binary)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: binary.path)
        return url
    }

    func testOnlyKnownOldInactiveAppsQualifyAndSearchStillApplies() throws {
        let root = try fixture()
        let apps = Applications(home: root, applications: root)
        let unknown = try install("A", in: root)
        let recent = try install("B", in: root)
        let cutoff = try install("C", in: root)
        let active = try install("D", in: root)
        let invalid = try install("E", in: root)
        let now = Date.now
        let old = now.addingTimeInterval(-90 * 86_400)
        let dates = [recent: old.addingTimeInterval(1), cutoff: old, active: old, invalid: now.addingTimeInterval(600)]
        let report = try apps.triage(measure: false, ignoring: .init()) { dates[$0] }
        XCTAssertTrue(report.sizes.isEmpty)
        XCTAssertNil(report.lastUsed[unknown])
        XCTAssertNil(report.lastUsed[invalid])
        func matches(_ query: String, _ inactive: Bool) -> [URL] {
            report.matching(query, order: .oldest, inactiveOnly: inactive, running: ["org.example.D"], on: now).map(\.url)
        }
        XCTAssertEqual(matches("", false), [cutoff, recent, unknown, active, invalid])
        XCTAssertEqual(matches("", true), [cutoff])
        XCTAssertEqual(matches(" ORG.EXAMPLE.C ", true), [cutoff])
        XCTAssertTrue(matches("example.b", true).isEmpty)
    }

    func testLargestCountsOnlyAppBundlesAndSkipsIgnoredTrees() throws {
        let root = try fixture()
        let apps = Applications(home: root, applications: root)
        let small = try install("Alpha", in: root)
        let ignored = try install("Beta", in: root)
        let big = try install("Gamma", in: root, size: 131_072)
        let rules = IgnoreList(paths: [ignored.appending(path: "Contents/Info.plist").path])
        let report = try apps.triage(measure: true, ignoring: rules) { url in
            XCTAssertNotEqual(url, ignored)
            return nil
        }
        XCTAssertNil(report.sizes[ignored])
        XCTAssertEqual(report.sizes[big], try XCTUnwrap(ToolItem.capture(big, label: "Gamma")).bytes)
        XCTAssertEqual(report.matching("", order: .largest, inactiveOnly: false, running: []).map(\.url),
                       [big, small, ignored])
        XCTAssertEqual(report.matching("", order: .name, inactiveOnly: false, running: []).map(\.url),
                       [small, ignored, big])
    }

    func testCancellationStopsMeasurement() async throws {
        let root = try fixture()
        let apps = Applications(home: root, applications: root)
        _ = try install("Cancel", in: root)
        let task = Task {
            try apps.triage(measure: true, ignoring: .init()) { _ in
                withUnsafeCurrentTask { $0?.cancel() }
                return nil
            }
        }
        do { _ = try await task.value; XCTFail("Cancelled scan produced a report") }
        catch is CancellationError {}
    }
}
