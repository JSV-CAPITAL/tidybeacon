import Foundation
import XCTest
@testable import CoveCore

final class BrowserStorageTests: XCTestCase {
    private let fm = FileManager.default
    private let chrome = "Google/Chrome/Default"
    private let firefox = "Firefox/Profiles/abcd1234.default-release"

    @discardableResult
    private func cache(_ home: URL, _ path: String) throws -> URL {
        let url = home.appending(path: "Library/Caches/\(path)", directoryHint: .isDirectory)
        try fm.createDirectory(at: url, withIntermediateDirectories: true)
        try Data(repeating: 42, count: 8192).write(to: url.appending(path: "artifact"))
        return url
    }

    func testOnlyKnownCachesAreOfferedAndSelectedTreeMovesAsAUnit() throws {
        let home = try fixture()
        let storage = BrowserStorage(home: home)
        XCTAssertTrue(try storage.scan { _ in false }.items.isEmpty)
        let web = try cache(home, "\(chrome)/Cache/Cache_Data")
        let code = try cache(home, "Google/Chrome/Profile 2/Code Cache/js")
        let firefoxEntries = try cache(home, "\(firefox)/cache2/entries")
        let firefoxCache = firefoxEntries.deletingLastPathComponent()
        let sensitive = try cache(home, "\(chrome)/Cookies")
        try cache(home, "\(chrome)/Service Worker/CacheStorage")
        try cache(home, "\(chrome)/Code Cache/unknown")
        try cache(home, "Google/Chrome/Profile copied/Cache/Cache_Data")
        try cache(home, "\(firefox)/sessionstore-backups")
        try cache(home, "Firefox/Profiles/unrelated/cache2/entries")
        let result = try storage.scan { _ in false }
        XCTAssertEqual(Set(result.items.map(\.url)), [web, code, firefoxCache])
        let rules = IgnoreList(paths: [firefoxEntries.appending(path: "artifact").path, code.path])
        XCTAssertEqual(try storage.scan(ignoring: rules) { _ in false }.items.map(\.url), [web])
        XCTAssertTrue(result.running.isEmpty)
        XCTAssertEqual(result.skipped, 0)
        let selected = try XCTUnwrap(result.items.first { $0.url == firefoxCache })
        XCTAssertTrue(selected.label.contains("abcd1234.default-release"))
        let moved = home.appending(path: "moved")
        let receipts = storage.clean([selected], isRunning: { _ in false }) { try self.fm.moveItem(at: $0, to: moved) }
        XCTAssertNil(try XCTUnwrap(receipts.first).failure)
        XCTAssertTrue(fm.fileExists(atPath: moved.appending(path: "entries/artifact").path))
        XCTAssertTrue(fm.fileExists(atPath: web.path))
        XCTAssertTrue(fm.fileExists(atPath: sensitive.path))
    }

    func testRunningBrowsersAreWithheldAndRecheckedForEachMove() throws {
        let home = try fixture()
        let storage = BrowserStorage(home: home)
        try cache(home, "\(chrome)/Cache/Cache_Data")
        try cache(home, "\(chrome)/Code Cache/wasm")
        try cache(home, "\(firefox)/cache2/entries")
        let active = try storage.scan { $0 == "com.google.Chrome" || $0 == "org.mozilla.nightly" }
        XCTAssertTrue(active.items.isEmpty)
        XCTAssertEqual(active.running, ["Google Chrome", "Firefox"])
        let selected = try storage.scan { $0 == "org.mozilla.firefox" }.items
        XCTAssertEqual(selected.count, 2)
        var moved = [URL]()
        let receipts = storage.clean(selected, isRunning: { $0 == "com.google.Chrome" && !moved.isEmpty }) {
            moved.append($0)
        }
        XCTAssertEqual(moved, [selected[0].url])
        XCTAssertEqual(receipts.compactMap(\.failure).count, 1)
    }

    func testRefusesChangedTreesUnrelatedPathsLinksAndRepositoryMarkers() throws {
        let home = try fixture()
        let storage = BrowserStorage(home: home)
        let web = try cache(home, "\(chrome)/Cache/Cache_Data")
        let code = try cache(home, "\(chrome)/Code Cache/js")
        let firefoxEntries = try cache(home, "\(firefox)/cache2/entries")
        let selected = try storage.scan { _ in false }.items
        XCTAssertEqual(selected.count, 3)
        try Data("changed".utf8).write(to: web.appending(path: "artifact"))
        try Data().write(to: firefoxEntries.appending(path: ".git"))
        let parent = code.deletingLastPathComponent()
        let relocated = home.appending(path: "other", directoryHint: .isDirectory)
        try fm.moveItem(at: parent, to: relocated)
        try fm.createSymbolicLink(at: parent, withDestinationURL: relocated)
        let history = try cache(home, "\(chrome)/History")
        let unrelated = try XCTUnwrap(ToolItem.capture(history, label: "Web cache"))
        let receipts = storage.clean(selected + [unrelated], isRunning: { _ in false }) { _ in XCTFail("Unsafe move") }
        XCTAssertEqual(receipts.compactMap(\.failure).count, 4)
        let current = try storage.scan { _ in false }
        XCTAssertEqual(current.items.map(\.url), [web])
        XCTAssertEqual(current.skipped, 2)
    }

    func testOtherChromiumRootsAreReservedEvenWhenProfilesAreUnsupported() throws {
        let home = try fixture()
        let storage = BrowserStorage(home: home)
        let names = ["Chromium", "BraveSoftware/Brave-Browser", "Microsoft Edge", "Vivaldi"]
        for name in names {
            try cache(home, "\(name)/Default/Cache/Cache_Data")
            let root = home.appending(path: "Library/Caches/\(name)")
            XCTAssertTrue(BrowserStorage.containsCache(root, home: home))
            XCTAssertTrue(BrowserStorage.containsCache(root.appending(path: "Unknown/Cache"), home: home))
        }
        XCTAssertEqual(try storage.scan { _ in false }.items.count, names.count)
        XCTAssertFalse(BrowserStorage.containsCache(home.appending(path: "Library/Caches/ChromiumOther"), home: home))
    }
}
