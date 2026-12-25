import Foundation
import XCTest
@testable import CoveCore

final class ApplicationsTests: XCTestCase {
    private let fm = FileManager.default
    private let id = "org.example.Sample"

    @discardableResult
    private func write(_ root: URL, _ path: String, _ data: Data = Data("fixture".utf8)) throws -> URL {
        let url = root.appending(path: path, directoryHint: .notDirectory)
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url, options: .atomic)
        return url
    }

    private func install(_ root: URL, name: String = "Sample", identifier: String? = nil) throws -> URL {
        let url = root.appending(path: "\(name).app", directoryHint: .isDirectory)
        let plist = try PropertyListSerialization.data(fromPropertyList: [
            "CFBundlePackageType": "APPL", "CFBundleIdentifier": identifier ?? id,
            "CFBundleShortVersionString": "2.0", "CFBundleExecutable": "Sample"
        ], format: .binary, options: 0)
        try write(url, "Contents/Info.plist", plist)
        let binary = try write(url, "Contents/MacOS/Sample")
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: binary.path)
        return url
    }

    func testOnlyDirectThirdPartyAppsAndExactRelatedItemsAreOffered() throws {
        let home = try fixture()
        let root = home.appending(path: "Shared", directoryHint: .isDirectory)
        let apps = Applications(home: home, applications: root)
        let app = try install(root)
        _ = try install(root, name: "System", identifier: "com.apple.Finder")
        _ = try install(root, name: "Self", identifier: "org.diskcove.app")
        _ = try install(root, name: "Invalid", identifier: "org.bad/../../Documents")
        _ = try install(root, name: "Nested/Other")
        try write(root, "NotABundle.app/note")
        try fm.createSymbolicLink(at: root.appending(path: "Link.app"), withDestinationURL: app)
        let plist = try write(home, "Library/Preferences/\(id).plist")
        let cache = try write(home, "Library/Caches/\(id)/image")
        try write(home, "Library/Caches/\(id)-Other/data")
        try write(home, "Library/Application Support/\(id)/user-data")
        let unrelated = try write(home, "Documents/data")
        try fm.createDirectory(at: home.appending(path: "Library/Logs"), withIntermediateDirectories: true)
        try fm.createSymbolicLink(at: home.appending(path: "Library/Logs/\(id)"),
                                  withDestinationURL: unrelated.deletingLastPathComponent())
        let result = try apps.scan()
        XCTAssertEqual(result.apps.map(\.url), [app])
        let review = try apps.prepare(XCTUnwrap(result.apps.first))
        XCTAssertEqual(review.version, "2.0")
        XCTAssertNil(review.blocked)
        XCTAssertNotNil(review.bytes)
        XCTAssertEqual(Set(review.extras.map(\.url)), [cache.deletingLastPathComponent(), plist])
        let invalid = apps.execute(review, extras: [unrelated], isRunning: { _ in false }) { _ in XCTFail() }
        XCTAssertNotNil(invalid.first?.failure)
        var moved: [URL] = []
        let results = apps.execute(review, extras: [plist], isRunning: { _ in false }) { url in
            try fm.moveItem(at: url, to: home.appending(path: url.lastPathComponent))
            moved.append(url)
        }
        XCTAssertEqual(moved, [app, plist])
        XCTAssertTrue(results.compactMap(\.failure).isEmpty)
        XCTAssertTrue(fm.fileExists(atPath: cache.path))
    }

    func testRunningAppUnpreparedAppOrFailedMoveKeepsRelatedItems() throws {
        let home = try fixture()
        let root = home.appending(path: "Shared", directoryHint: .isDirectory)
        let apps = Applications(home: home, applications: root)
        let app = try install(root)
        let prefs = try write(home, "Library/Preferences/\(id).plist")
        let scanned = try XCTUnwrap(apps.scan().apps.first)
        let noPlan = apps.execute(scanned, extras: [], isRunning: { _ in false }) { _ in XCTFail() }
        XCTAssertNotNil(noPlan.first?.failure)
        let prepared = try apps.prepare(scanned)
        let active = apps.execute(prepared, extras: [prefs], isRunning: { $0 == id }) { _ in XCTFail() }
        XCTAssertEqual(active.compactMap(\.failure).count, 2)
        let denied = apps.execute(prepared, extras: [prefs], isRunning: { _ in false }) { url in
            XCTAssertEqual(url, app)
            throw CocoaError(.fileWriteNoPermission)
        }
        XCTAssertEqual(denied.compactMap(\.failure).count, 2)
    }

    func testSwappedBundleAndChangedContentsAreRejected() throws {
        let home = try fixture()
        let root = home.appending(path: "Shared", directoryHint: .isDirectory)
        let apps = Applications(home: home, applications: root)
        let bundle = try install(root)
        let selected = try XCTUnwrap(apps.scan().apps.first)
        let prepared = try apps.prepare(selected)
        try write(bundle, "Contents/Resources/new")
        let changed = apps.execute(prepared, extras: [], isRunning: { _ in false }) { _ in XCTFail() }
        XCTAssertNotNil(changed.first?.failure)
        let relocated = home.appending(path: "Replaced.app")
        try fm.moveItem(at: bundle, to: relocated)
        try fm.createSymbolicLink(at: bundle, withDestinationURL: relocated)
        XCTAssertNotNil(try apps.prepare(selected).blocked)
        let swapped = apps.execute(prepared, extras: [], isRunning: { _ in false }) { _ in XCTFail() }
        XCTAssertNotNil(swapped.first?.failure)
    }

    func testInaccessibleApplicationRootOrUnreadablePlistSuppressesExtras() throws {
        let home = try fixture()
        let root = home.appending(path: "Shared", directoryHint: .isDirectory)
        let apps = Applications(home: home, applications: root)
        _ = try install(root)
        try write(home, "Library/Preferences/\(id).plist")
        let selected = try XCTUnwrap(apps.scan().apps.first)
        XCTAssertEqual(try apps.prepare(selected).extras.count, 1)
        let other = home.appending(path: "Applications")
        try fm.createSymbolicLink(at: other, withDestinationURL: root)
        XCTAssertTrue(try apps.prepare(selected).extras.isEmpty)
        try fm.removeItem(at: other)
        try write(other, "Broken.app/Contents/Info.plist", Data())
        XCTAssertTrue(try apps.prepare(selected).extras.isEmpty)
    }

    func testSharedIdentifierProtectsPreferencesEvenWhenSecondAppAppearsAfterReview() throws {
        let home = try fixture()
        let root = home.appending(path: "Shared", directoryHint: .isDirectory)
        let apps = Applications(home: home, applications: root)
        let bundle = try install(root)
        let prefs = try write(home, "Library/Preferences/\(id).plist")
        let selected = try XCTUnwrap(apps.scan().apps.first)
        let prepared = try apps.prepare(selected)
        XCTAssertEqual(prepared.extras.map(\.url), [prefs])
        let copy = try install(home.appending(path: "Applications"), name: ".Hidden", identifier: id.lowercased())
        try fm.removeItem(at: copy.appending(path: "Contents/MacOS/Sample"))
        XCTAssertTrue(try apps.prepare(selected).extras.isEmpty)
        let results = apps.execute(prepared, extras: [prefs], isRunning: { _ in false }) { url in
            XCTAssertEqual(url, bundle)
            try fm.moveItem(at: url, to: home.appending(path: "Moved.app"))
        }
        XCTAssertEqual(results.map { $0.failure == nil }, [true, false])
        XCTAssertTrue(fm.fileExists(atPath: prefs.path))
    }
}
