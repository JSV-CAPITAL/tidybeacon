import Foundation
import XCTest
@testable import CoveCore

final class BackgroundItemsTests: XCTestCase {
    private let fm = FileManager.default

    private func install(_ url: URL, name: String) throws -> URL {
        let binary = url.appending(path: "Contents/MacOS/" + name)
        try fm.createDirectory(at: binary.deletingLastPathComponent(), withIntermediateDirectories: true)
        let plist = ["CFBundleExecutable": name, "CFBundleIdentifier": "org.example.\(name)", "CFBundlePackageType": "APPL"]
        try PropertyListEncoder().encode(plist).write(to: url.appending(path: "Contents/Info.plist"))
        try Data([1]).write(to: binary)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: binary.path)
        return binary
    }

    private func agent(_ root: URL, _ label: String, _ program: URL) throws {
        let agents = root.appending(path: "Library/LaunchAgents")
        try fm.createDirectory(at: agents, withIntermediateDirectories: true)
        try PropertyListEncoder().encode(["Label": label, "Program": program.path])
            .write(to: agents.appending(path: label + ".plist"))
    }

    private func review(_ root: URL, ignoring ignored: IgnoreList = .init()) throws -> BackgroundItems {
        let startup = StartupItems(home: root, library: root.appending(path: "Shared")) { args in
            XCTAssertEqual(args.first, "print-disabled")
            return "disabled services = {\n}"
        }
        return try BackgroundItems(startup: startup, applications: Applications(home: root, applications: root.appending(path: "Tools")),
                                   ignoring: ignored)
    }

    func testMissingAndLinkedProgramsStayUnattributedAndReadOnly() throws {
        let root = try fixture()
        let app = root.appending(path: "Tools/Editor.app", directoryHint: .isDirectory)
        let binary = try install(app, name: "Editor")
        let link = binary.deletingLastPathComponent().appending(path: "Link")
        try fm.createSymbolicLink(at: link, withDestinationURL: binary)
        try agent(root, "org.example.Agent", binary)
        try agent(root, "org.example.Broken", link)
        try agent(root, "org.example.Missing", root.appending(path: "Tools/Editor.app.old/Contents/MacOS/Editor"))
        try agent(root, "org.example.Removable", URL(filePath: "/Volumes/Disconnected/Helper", directoryHint: .notDirectory))
        let report = try review(root)
        XCTAssertEqual(report.entries.compactMap(\.owner), [app])
        XCTAssertEqual(report.entries.filter(\.missing).map(\.label), ["org.example.Missing"])
        XCTAssertTrue(report.entries.filter { $0.owner == nil }.allSatisfy { $0.agent?.blocked != nil })
        XCTAssertTrue(try review(root, ignoring: .init(paths: [app.path])).entries.compactMap(\.owner).isEmpty)
    }

    func testBaselineTracksEmbeddedComponentsWithoutNamesOrInferredLegacyChanges() throws {
        let root = try fixture()
        let app = root.appending(path: "Tools/Editor.app")
        _ = try install(app, name: "Editor")
        let original = try review(root)
        let baseline = try XCTUnwrap(original.baseline())
        let legacy = try XCTUnwrap(original.launch.baseline())
        let share = app.appending(path: "Contents/PlugIns/Private.appex")
        _ = try install(share, name: "Share")
        let added = try review(root)
        let component = try XCTUnwrap(added.entries.first)
        XCTAssertNil(component.agent)
        XCTAssertNil(component.change(from: legacy))
        XCTAssertEqual(component.change(from: baseline), .new)
        let snapshot = try XCTUnwrap(added.baseline())
        XCTAssertFalse(String(decoding: try JSONEncoder().encode(snapshot), as: UTF8.self).contains("Private"))
        XCTAssertNil(component.change(from: snapshot))
        _ = try install(share, name: "Changed")
        XCTAssertEqual(try review(root).entries.first?.change(from: snapshot), .changed)
    }

    func testUnsupportedAppsLeaveLaunchReviewAvailableWithoutReplacingFullBaseline() throws {
        let root = try fixture()
        let app = root.appending(path: "Tools/Editor.app")
        let binary = try install(app, name: "Editor")
        try agent(root, "org.example.Agent", binary)
        let baseline = try XCTUnwrap(review(root).baseline())
        let link = root.appending(path: "Tools/Link.app")
        try fm.createSymbolicLink(at: link, withDestinationURL: app)
        try fm.createDirectory(at: root.appending(path: "Tools/Unknown.app"), withIntermediateDirectories: true)
        let report = try review(root)
        XCTAssertEqual(report.skippedApps, 2)
        XCTAssertEqual(Set(report.appIssues.map { $0.url.lastPathComponent }), ["Unknown.app", "Link.app"])
        XCTAssertTrue(report.launch.issues.isEmpty)
        XCTAssertNotNil(report.launch.baseline())
        XCTAssertNil(report.baseline())
        XCTAssertNil(try XCTUnwrap(report.entries.first).change(from: baseline))
    }

    func testPartialScanOnlyComparesVerifiedTargets() throws {
        let root = try fixture()
        let app = root.appending(path: "Tools/Editor.app")
        let binary = try install(app, name: "Editor")
        let ext = try install(app.appending(path: "Contents/PlugIns/Share.appex"), name: "Share")
        try agent(root, "org.example.Agent", binary)
        let baseline = try XCTUnwrap(review(root).baseline())
        try fm.removeItem(at: ext)
        try agent(root, "org.example.New", binary)
        try Data("broken".utf8).write(to: root.appending(path: "Library/LaunchAgents/Unverified.plist"))
        let report = try review(root)
        XCTAssertEqual(report.launch.issues.count, 1)
        XCTAssertEqual(report.appIssues.count, 1)
        XCTAssertNil(report.baseline())
        XCTAssertNil(report.launch.baseline())
        XCTAssertEqual(report.entries.filter { $0.change(from: baseline) != nil }.map(\.label), ["org.example.New"])
    }

    func testLiveReadingRequiresExactUniqueExecutableAndSameLifetime() throws {
        let root = try fixture()
        let binary = try install(root.appending(path: "Tools/Editor.app"), name: "Editor")
        try agent(root, "org.example.Agent", binary)
        let report = try review(root)
        let key = try XCTUnwrap(report.entries.first?.id)
        func sample(_ tick: UInt64, start: UInt64 = 3) -> AppUsage {
            AppUsage(pid: 404, startSeconds: start, startMicros: 0, sampled: tick * 4, busy: tick, residentBytes: 1234)
        }
        let prior = ProcessReport(apps: [:], samples: [404: sample(1)], previous: nil, date: .now - 1) { _ in binary.path }
        let now = ProcessReport(apps: [:], samples: [404: sample(2)], previous: prior, date: .now) { _ in binary.path }
        let live = report.usage(in: now, path: { _ in binary.path }, current: { _ in sample(3) })
        XCTAssertEqual(live[key]?.cpu, 0.25)
        XCTAssertEqual(live[key]?.memory, 1234)
        XCTAssertTrue(report.usage(in: now, path: { _ in binary.path }, current: { _ in sample(3, start: 4) }).isEmpty)
        XCTAssertTrue(report.usage(in: now, path: { _ in "/Other/Editor" }, current: { _ in sample(3) }).isEmpty)
        try agent(root, "org.example.Another", binary)
        XCTAssertTrue(try review(root).usage(in: now, path: { _ in binary.path }, current: { _ in sample(3) }).isEmpty)
    }
}
