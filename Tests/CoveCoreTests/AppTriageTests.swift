import Foundation
import XCTest
@testable import CoveCore

final class AppTriageTests: XCTestCase {
    private func install(_ name: String, in root: URL, size: Int = 4096, id: String? = nil, version: String = "1.0") throws -> URL {
        let url = root.appending(path: "\(name).app", directoryHint: .isDirectory)
        let binary = url.appending(path: "Contents/MacOS/test")
        try FileManager.default.createDirectory(at: binary.deletingLastPathComponent(), withIntermediateDirectories: true)
        let data = try PropertyListSerialization.data(fromPropertyList: [
            "CFBundlePackageType": "APPL", "CFBundleIdentifier": id ?? "org.example.\(name)",
            "CFBundleExecutable": "test", "CFBundleShortVersionString": version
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
        XCTAssertEqual(report.inventory.excluded.map(\.url), [ignored])
        XCTAssertEqual(report.sizes[big], try XCTUnwrap(ToolItem.capture(big, label: "Gamma")).bytes)
        XCTAssertEqual(report.matching("", order: .largest, inactiveOnly: false, running: []).map(\.url),
                       [big, small])
        XCTAssertEqual(report.matching("", order: .name, inactiveOnly: false, running: []).map(\.url),
                       [small, big])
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

    func testFootprintIncludesLibraryDataOnceAndKeepsIgnoredDataOutOfRanking() throws {
        let root = try fixture()
        let tools = root.appending(path: "Tools")
        let apps = Applications(home: root, applications: tools)
        let light = try install("Light", in: tools)
        let heavy = try install("Heavy", in: tools, size: 131_072)
        let library = root.appending(path: "Library")
        let support = library.appending(path: "Application Support/org.example.Light")
        let cache = support.appending(path: "GPUCache")
        let logs = library.appending(path: "Logs/org.example.Light")
        for dir in [cache, logs] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try Data(repeating: 1, count: 262_144).write(to: dir.appending(path: "data_0"))
        }
        try Data("index".utf8).write(to: cache.appending(path: "index"))
        let result = try apps.manager(measuring: .footprint, ignoring: .init())
        XCTAssertEqual(result.matching("", order: .largest, inactiveOnly: false, running: []).first?.url, heavy)
        XCTAssertEqual(result.matching("", order: .footprint, inactiveOnly: false, running: []).first?.url, light)
        let expected = try [light, support, logs].map { try XCTUnwrap(ToolItem.allocatedSize($0)) }.reduce(0, +)
        XCTAssertEqual(result.footprints[light], expected)
        let app = try XCTUnwrap(result.apps.first { $0.url == light })
        XCTAssertNil(AppPlan([app], extras: []))
        XCTAssertEqual(try apps.managerReview(app, ignoring: .init()).footprint, expected)
        let filtered = try apps.manager(measuring: .footprint, ignoring: IgnoreList(paths: [logs.path, cache.path]))
        XCTAssertEqual(filtered.footprints[light], result.sizes[light])
    }

    func testVendorCopiesAreReadOnlyAndOlderOnlyForComparableVersions() throws {
        let root = try fixture()
        let tools = root.appending(path: "Tools")
        let vendor = tools.appending(path: "Vendor")
        let apps = Applications(home: root, applications: tools)
        let current = try install("Editor", in: tools, version: "2.10")
        let old = try install("Archive", in: vendor, id: "org.example.Editor", version: "2.9")
        let beta = try install("Beta", in: vendor, id: "org.example.Editor", version: "3.0-beta")
        _ = try install("Other", in: tools)
        _ = try install("Embedded", in: current.appending(path: "Contents"))
        _ = try install("Outside", in: root)
        try FileManager.default.createSymbolicLink(at: tools.appending(path: "Linked"), withDestinationURL: root)
        let receipt = old.appending(path: "Contents/_MASReceipt/receipt")
        try FileManager.default.createDirectory(at: receipt.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("fixture".utf8).write(to: receipt)
        XCTAssertEqual(try apps.scan().apps.count, 2)
        let result = try apps.manager(measuring: .name, ignoring: .init())
        XCTAssertEqual(result.apps.count, 4)
        let copies = result.matching("", order: .name, inactiveOnly: false, running: [], copiesOnly: true)
        XCTAssertEqual(Set(copies.map(\.url)), [current, old, beta])
        XCTAssertEqual(result.older, [old])
        XCTAssertEqual(result.sources[old], "App Store receipt")
        let nested = try XCTUnwrap(copies.first { $0.url == old })
        let review = try apps.managerReview(nested, ignoring: .init())
        XCTAssertNotNil(review.blocked)
        XCTAssertNotNil(review.bytes)
        XCTAssertTrue(review.extras.isEmpty)
        XCTAssertNil(AppPlan([review], extras: []))
        XCTAssertTrue(try apps.prepare(XCTUnwrap(copies.first { $0.url == current })).sharedData)
        let shared = root.appending(path: "Library/Application Support/org.example.Editor")
        try FileManager.default.createDirectory(at: shared, withIntermediateDirectories: true)
        try Data(repeating: 3, count: 65_536).write(to: shared.appending(path: "documents"))
        let storage = try apps.manager(measuring: .footprint, ignoring: .init())
        for copy in copies { XCTAssertEqual(storage.footprints[copy.url], storage.sizes[copy.url]) }
    }

    func testManagerStreamsInventoryThenUsesOnlyRecentMatchingBundleSizes() throws {
        let root = try fixture()
        let tools = root.appending(path: "Tools")
        let apps = Applications(home: root, applications: tools)
        let alpha = try install("PrivateEditor", in: tools)
        let beta = try install("Beta", in: tools)
        let fm = FileManager.default
        try fm.createDirectory(at: root.appending(path: "Library/Application Support"), withIntermediateDirectories: true)
        var snapshots = [AppTriage]()
        let first = try apps.manager(measuring: .largest, ignoring: .init()) { snapshots.append($0) }
        XCTAssertEqual(snapshots.first?.apps.count, 2)
        XCTAssertTrue(try XCTUnwrap(snapshots.first).sizes.isEmpty)
        XCTAssertTrue(first.cached.isEmpty)
        XCTAssertEqual(first.processed, 2)
        XCTAssertEqual(first.sizes.count, 2)
        let file = root.appending(path: "Library/Application Support/DiskCove/AppSizes.json")
        let archive = try Data(contentsOf: file)
        XCTAssertNil(archive.range(of: Data("PrivateEditor".utf8)))
        XCTAssertNil(archive.range(of: Data(root.path.utf8)))
        let reopened = try Applications(home: root, applications: tools).manager(measuring: .name, ignoring: .init())
        XCTAssertEqual(reopened.cached, [alpha, beta])
        XCTAssertEqual(reopened.sizes, first.sizes)
        let alphaApp = try XCTUnwrap(reopened.apps.first { $0.url == alpha })
        XCTAssertNil(AppPlan([alphaApp], extras: []))

        // An edit to a resource can leave the bundle, plist and executable stamps unchanged.
        try Data(repeating: 89, count: 131_072).write(to: alpha.appending(path: "Contents/Resource"))
        let fresh = try apps.managerReview(alphaApp, ignoring: .init())
        XCTAssertGreaterThan(try XCTUnwrap(fresh.bytes), try XCTUnwrap(first.sizes[alpha]))
        _ = try install("Beta", in: tools, version: "2.0")
        let changed = try apps.manager(measuring: .largest, ignoring: .init())
        XCTAssertEqual(changed.cached, [alpha])
        let forced = try apps.manager(measuring: .largest, ignoring: .init(), refresh: true)
        XCTAssertTrue(forced.cached.isEmpty)
        XCTAssertEqual(forced.sizes[alpha], fresh.bytes)
        let ignored = try apps.manager(measuring: .largest, ignoring: IgnoreList(paths: [alpha.path]))
        XCTAssertEqual(ignored.cached, [beta])
        XCTAssertNil(ignored.sizes[alpha])

        try Data("broken".utf8).write(to: file)
        let rebuilt = try apps.manager(measuring: .largest, ignoring: .init())
        XCTAssertTrue(rebuilt.cached.isEmpty)
        XCTAssertEqual(rebuilt.sizes, forced.sizes)
    }

    func testManagerDoesNotAssociateEarlierUpdatesWithAReinstalledCopy() throws {
        let root = try fixture()
        let tools = root.appending(path: "Tools")
        let apps = Applications(home: root, applications: tools)
        let original = try install("Editor", in: tools)
        _ = try install("Duplicate", in: tools, id: "org.example.Editor")
        let inventory = try apps.manager(measuring: .name, ignoring: .init())
        let app = try XCTUnwrap(inventory.apps.first { $0.url == original })
        let match = CatalogMatch(app: app, status: .newer, latest: "3.0", token: "editor")
        let check = UpdateCheck(rows: [UpdateRow(app: app, catalog: match, upgrade: nil, release: nil)],
                                warnings: [], date: .now, catalogFailed: false)
        XCTAssertEqual(Array(inventory.availableUpdates(in: check).keys), [original])
        XCTAssertTrue(inventory.availableUpdates(in: nil).isEmpty)
        try FileManager.default.moveItem(at: original, to: root.appending(path: "Previous.app"))
        _ = try install("Editor", in: tools)
        let replaced = try apps.manager(measuring: .name, ignoring: .init())
        XCTAssertTrue(replaced.availableUpdates(in: check).isEmpty)
        XCTAssertNotNil(try apps.managerReview(app, ignoring: .init()).blocked)
    }

    func testAppComponentsUseExactPathsAndSkipLinkedExtensions() throws {
        let root = try fixture()
        let tools = root.appending(path: "Tools")
        let apps = Applications(home: root, applications: tools)
        let bundle = try install("App", in: tools)
        let plugin = bundle.appending(path: "Contents/PlugIns/Share.appex", directoryHint: .isDirectory)
        let fm = FileManager.default
        try fm.createDirectory(at: plugin, withIntermediateDirectories: true)
        try fm.createSymbolicLink(at: plugin.deletingLastPathComponent().appending(path: "Link.appex"), withDestinationURL: plugin)
        let agents = root.appending(path: "Library/LaunchAgents")
        try fm.createDirectory(at: agents, withIntermediateDirectories: true)
        for (name, target) in [("App", bundle.path), ("Other", bundle.path + ".other")] {
            let plist = ["Label": "org.example." + name, "Program": target + "/Contents/MacOS/test"]
            try PropertyListEncoder().encode(plist).write(to: agents.appending(path: name + ".plist"))
        }
        let startup = StartupItems(home: root, library: root.appending(path: "Shared")) { args in
            XCTAssertEqual(args.first, "print-disabled")
            return "disabled services = {\n}"
        }
        let app = try XCTUnwrap(apps.scan().apps.first)
        let result = try AppComponents(app: app, startup: startup, ignoring: .init())
        XCTAssertEqual(Set(result.entries.map(\.url)), [plugin, agents.appending(path: "App.plist")])
        XCTAssertTrue(result.partial)
        XCTAssertThrowsError(try AppComponents(app: app, startup: startup, ignoring: IgnoreList(paths: [plugin.path])))
    }
}
