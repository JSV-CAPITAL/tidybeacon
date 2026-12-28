import Foundation
import XCTest
@testable import CoveCore

final class LeftoversTests: XCTestCase {
    private let fm = FileManager.default
    private let id = "org.example.Retired"
    private let old = Date(timeIntervalSinceNow: -31 * 86_400)

    private func setupScan() throws -> (URL, Leftovers) {
        let home = try fixture()
        let root = home.appending(path: "Apps", directoryHint: .isDirectory)
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        return (home, Leftovers(home: home, applications: root))
    }

    @discardableResult
    private func write(_ home: URL, _ path: String, plist: [String: String]? = nil) throws -> URL {
        let file = home.appending(path: path, directoryHint: .notDirectory)
        let folder = file.deletingLastPathComponent()
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        let data = try plist.map {
            try PropertyListSerialization.data(fromPropertyList: $0, format: .binary, options: 0)
        } ?? Data(repeating: 42, count: 4096)
        try data.write(to: file, options: .atomic)
        for url in [file, folder] { try fm.setAttributes([.modificationDate: old], ofItemAtPath: url.path) }
        return file
    }

    @discardableResult
    private func leftovers(_ home: URL, _ name: String) throws -> [URL] {
        let cache = try write(home, "Library/Caches/\(name)/preview")
        let prefs = try write(home, "Library/Preferences/\(name).plist", plist: ["setting": "on"])
        return [cache.deletingLastPathComponent(), prefs]
    }

    func testRetryCannotReuseTwoLocationEvidenceFromACompletedMove() throws {
        let (home, scan) = try setupScan()
        let paths = try leftovers(home, id)
        let items = try scan.scan { _ in false }.items
        let prefs = try XCTUnwrap(items.first { $0.url == paths[1] })
        let group = try XCTUnwrap(CleanupRetry.files(.leftovers, items, results: [.tool(.held(prefs, .inUse))]).first)
        let apps = Applications(home: home, applications: home.appending(path: "Apps", directoryHint: .isDirectory))
        func review(known: Bool) throws -> CleanupRetry.Review? {
            try group.review(ignoring: .init(), history: nil, applications: apps,
                             isRunning: { _ in false }, isKnown: { _ in known })
        }
        XCTAssertEqual(try review(known: false)?.count, 1)
        XCTAssertNil(try review(known: true))
        try fm.moveItem(at: paths[0], to: home.appending(path: "moved"))
        XCTAssertNil(try review(known: false))
        XCTAssertTrue(fm.fileExists(atPath: prefs.url.path))
    }

    func testSingleLocationIsReadOnlyAndGeneratedWebCacheCanCorroboratePreferences() throws {
        let (home, scan) = try setupScan()
        let prefs = try write(home, "Library/Preferences/\(id).plist", plist: ["keep": "yes"])
        XCTAssertEqual(try scan.review { _ in false }.unconfirmed, [prefs])
        XCTAssertTrue(try scan.scan { _ in false }.items.isEmpty)
        XCTAssertTrue(try scan.review { _ in true }.unconfirmed.isEmpty)
        XCTAssertTrue(try scan.review(ignoring: IgnoreList(paths: [prefs.path])) { _ in false }.unconfirmed.isEmpty)
        let cache = "Library/Application Support/\(id)/Cache/Cache_Data"
        try write(home, cache + "/index")
        try write(home, cache + "/index-dir/the-real-index")
        let web = try write(home, cache + "/1234567890abcdef_0").deletingLastPathComponent()
        let report = try scan.review { _ in false }
        XCTAssertTrue(report.unconfirmed.isEmpty)
        XCTAssertEqual(report.items.map(\.url), [prefs, web])
        try write(home, cache + "/documents")
        XCTAssertTrue(try scan.review { _ in false }.items.isEmpty)
    }

    func testRequiresTwoOldLocationsAndMovesOnlyExplicitSelections() throws {
        let (home, scan) = try setupScan()
        let expected = try leftovers(home, id)
        let log = try write(home, "Library/Logs/\(id)/debug.log").deletingLastPathComponent()
        let data = try write(home, "Library/Application Support/\(id)/user")
        try write(home, "Library/Caches/com.example.Alone/one")
        try write(home, "Library/Preferences/com.example.AloneToo.plist")
        try write(home, "Library/Caches/com.example.Case/file")
        try write(home, "Library/Logs/com.example.case/file")
        try write(home, "Apps/Utilities/.localized")
        try write(home, "Apps/other")
        let result = try scan.scan { _ in false }
        XCTAssertEqual(result.items.map(\.url), [expected[0], log, expected[1]])
        XCTAssertTrue(try scan.scan(ignoring: IgnoreList(paths: [log.path])) { _ in false }.items.isEmpty)
        XCTAssertTrue(result.items.allSatisfy { $0.label.contains(id) })
        let selected = result.items.filter { $0.url != log }
        var moved = [URL]()
        let receipts = scan.clean(selected, isKnown: { _ in false }) { url in
            try fm.moveItem(at: url, to: home.appending(path: url.lastPathComponent))
            moved.append(url)
        }
        XCTAssertEqual(moved, expected)
        XCTAssertEqual(receipts.count, 2)
        XCTAssertTrue(receipts.compactMap(\.failure).isEmpty)
        XCTAssertTrue(fm.fileExists(atPath: data.path))
        XCTAssertTrue(fm.fileExists(atPath: log.path))
    }

    func testProtectsAppleSharedInstalledAndRegisteredApps() throws {
        let (home, scan) = try setupScan()
        for name in ["com.apple.Safari", "org.diskcove.app", "com.acme.shared", "group.com.acme",
                     "com.acme", "unrelated", id, "org.example.Helper", "org.elsewhere.Running"] {
            try leftovers(home, name)
        }
        try write(home, "Applications/Tools/.Old.app/Contents/Info.plist", plist: ["CFBundleIdentifier": id.uppercased()])
        XCTAssertTrue(try scan.scan { $0 == "org.elsewhere.Running" }.items.isEmpty)
    }

    func testWrappedMobileAppProtectsItsFilesAndRejectsLinkedOrAmbiguousBundles() throws {
        let (home, scan) = try setupScan()
        try leftovers(home, id)
        let sibling = try leftovers(home, "org.other.Gone")
        let root = home.appending(path: "Apps/Mobile.app")
        let inner = "Wrapper/Example.app"
        try write(root, inner + "/Info.plist", plist: ["CFBundleIdentifier": id])
        try fm.createSymbolicLink(atPath: root.appending(path: "WrappedBundle").path, withDestinationPath: inner)
        XCTAssertEqual(try scan.scan { _ in false }.items.map(\.url), sibling)
        let other = root.appending(path: "Wrapper/Other.app")
        try write(other, "Info.plist", plist: ["CFBundleIdentifier": "net.other.Also"])
        XCTAssertThrowsError(try scan.scan { _ in false })
        try fm.removeItem(at: other)
        let bundle = root.appending(path: inner)
        try fm.moveItem(at: bundle, to: home.appending(path: "outside"))
        try fm.createSymbolicLink(at: bundle, withDestinationURL: home.appending(path: "outside"))
        XCTAssertThrowsError(try scan.scan { _ in false })
    }

    func testOnlyExactRootOwnedAppleAliasesAreExempt() throws {
        let path = "/Applications/Safari.app"
        let destination = "../System/Cryptexes/App/System/Applications/Safari.app"
        XCTAssertTrue(Leftovers.systemAlias(path, owner: 0, destination: destination))
        XCTAssertTrue(Leftovers.systemAlias("/Applications/Utilities/Feedback Assistant.app", owner: 0,
            destination: "/System/Library/CoreServices/Applications/Feedback Assistant.app"))
        XCTAssertFalse(Leftovers.systemAlias(path, owner: 501, destination: destination))
        XCTAssertFalse(Leftovers.systemAlias(path, owner: 0, destination: "/System/Unexpected.app"))
        XCTAssertFalse(Leftovers.systemAlias("/Applications/Other.app", owner: 0, destination: destination))
        let (home, scan) = try setupScan()
        try fm.createSymbolicLink(atPath: home.appending(path: "Apps/Safari.app").path, withDestinationPath: destination)
        XCTAssertThrowsError(try scan.scan { _ in false })
    }

    func testRecentSiblingSymlinkAndPartialInventoryAreRejected() throws {
        let (home, scan) = try setupScan()
        let pair = try leftovers(home, id)
        try Data("new".utf8).write(to: pair[0].appending(path: "preview"))
        XCTAssertTrue(try scan.scan { _ in false }.items.isEmpty)
        try write(home, "Library/Caches/\(id)/preview")
        try fm.removeItem(at: pair[1])
        let personal = try write(home, "Documents/private")
        try fm.createSymbolicLink(at: pair[1], withDestinationURL: personal)
        XCTAssertTrue(try scan.scan { _ in false }.items.isEmpty)
        try fm.createSymbolicLink(at: home.appending(path: "Applications"), withDestinationURL: home)
        XCTAssertThrowsError(try scan.scan { _ in false })
        try fm.removeItem(at: home.appending(path: "Applications"))
        try write(home, "Apps/Broken.app/Contents/Info.plist")
        XCTAssertThrowsError(try scan.scan { _ in false })
    }

    func testRechecksRegistrationLocationSignatureAndNewInstallBetweenItems() throws {
        let (home, scan) = try setupScan()
        let pair = try leftovers(home, id)
        let items = try scan.scan { _ in false }.items
        XCTAssertEqual(items.count, 2)
        let active = scan.clean(items, isKnown: { _ in true }) { _ in XCTFail("Registered app") }
        XCTAssertEqual(active.compactMap(\.failure).count, 2)
        let foreign = try write(home, "Documents/\(id).plist")
        let forged = try XCTUnwrap(ToolItem.capture(foreign, label: "\(id) · Preferences"))
        let denied = scan.clean([forged], isKnown: { _ in false }) { _ in XCTFail("Wrong folder") }
        XCTAssertNotNil(denied.first?.failure)
        try write(home, "Library/Caches/\(id)/preview")
        let first = try XCTUnwrap(items.first)
        let stale = scan.clean([first], isKnown: { _ in false }) { _ in XCTFail("Replaced file") }
        XCTAssertNotNil(stale.first?.failure)

        let fresh = try scan.scan { _ in false }.items
        let receipts = scan.clean(fresh, isKnown: { _ in false }) { url in
            XCTAssertEqual(url, pair[0])
            try fm.moveItem(at: url, to: home.appending(path: "moved"))
            try write(home, "Apps/Reinstalled.app/Contents/Info.plist", plist: ["CFBundleIdentifier": id])
        }
        XCTAssertEqual(receipts.map { $0.failure == nil }, [true, false])
        XCTAssertTrue(fm.fileExists(atPath: pair[1].path))
    }

    func testRecognizedSupportCachesCanCorroborateButNeverReplaceTwoLocationEvidence() throws {
        let (home, scan) = try setupScan()
        let root = "Library/Application Support/\(id)"
        try write(home, root + "/GPUCache/index")
        let gpu = try write(home, root + "/GPUCache/data_0").deletingLastPathComponent()
        let personal = try write(home, root + "/Records")
        XCTAssertTrue(try scan.scan { _ in false }.items.isEmpty)
        let prefs = try write(home, "Library/Preferences/\(id).plist")
        let items = try scan.scan { _ in false }.items
        XCTAssertEqual(items.map(\.url), [prefs, gpu])
        let receipts = scan.clean(items.filter { $0.url == gpu }, isKnown: { _ in false }) { target in
            try fm.moveItem(at: target, to: home.appending(path: "moved"))
        }
        XCTAssertNil(try XCTUnwrap(receipts.first).failure)
        XCTAssertTrue(fm.fileExists(atPath: personal.path))
        XCTAssertTrue(fm.fileExists(atPath: prefs.path))
    }

    func testNamedCacheAloneRemainsReadOnlyEvenWithAnOldPreference() throws {
        let (home, scan) = try setupScan()
        try write(home, "Library/Application Support/Figma/GPUCache/index")
        let gpu = try write(home, "Library/Application Support/Figma/GPUCache/data_0").deletingLastPathComponent()
        let pref = try write(home, "Library/Preferences/com.figma.Desktop.plist")
        let manual = try scan.review { _ in false }
        XCTAssertEqual(Set(manual.unconfirmed), [gpu, pref])
        XCTAssertTrue(manual.items.isEmpty)
        XCTAssertTrue(try scan.scan { _ in false }.items.isEmpty)
        XCTAssertTrue(try scan.review { $0 == "com.figma.Desktop" }.unconfirmed.isEmpty)
        let ignore = IgnoreList(paths: [gpu.appending(path: "index").path])
        XCTAssertEqual(try scan.review(ignoring: ignore) { _ in false }.unconfirmed, [pref])
    }
}
