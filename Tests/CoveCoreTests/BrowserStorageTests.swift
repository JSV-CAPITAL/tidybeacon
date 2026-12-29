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
        XCTAssertEqual(result.profiles.count, 3)
        XCTAssertEqual(result.profiles["Google Chrome · Profile 2"]?.map(\.url), [code])
        let rules = IgnoreList(paths: [firefoxEntries.appending(path: "artifact").path, code.path])
        XCTAssertEqual(try storage.scan(ignoring: rules) { _ in false }.items.map(\.url), [web])
        XCTAssertTrue(result.running.isEmpty)
        XCTAssertEqual(result.skipped, 0)
        let selected = try XCTUnwrap(result.items.first { $0.url == firefoxCache })
        XCTAssertTrue(selected.label.contains("abcd1234.default-release"))
        let moved = home.appending(path: "moved")
        let receipts = storage.clean([selected], isRunning: { _ in false }) {
            try self.fm.moveItem(at: $0, to: moved)
            return moved
        }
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
            return nil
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
        let receipts = storage.clean(selected + [unrelated], isRunning: { _ in false }) { _ in XCTFail("Unsafe move"); return nil }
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

    @discardableResult
    private func store(_ home: URL, _ path: String) throws -> URL {
        let file = home.appending(path: path, directoryHint: .notDirectory)
        try fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(repeating: 3, count: 8192).write(to: file)
        return file
    }

    func testSafariSizesAreReadOnlyAndProfileScoped() throws {
        let home = try fixture()
        let storage = BrowserStorage(home: home)
        let container = "Library/Containers/com.apple.Safari/Data/Library"
        let id = UUID().uuidString
        let web = try store(home, "\(container)/WebKit/WebsiteData/Default/private.example/data")
        let history = try store(home, "Library/Safari/History.db")
        let profile = try store(home, "\(container)/Safari/Profiles/\(id)/History.db")
        try store(home, "\(container)/Safari/Profiles/unknown/History.db")
        let root = try cache(home, "com.apple.Safari")
        let report = try storage.measure(.safari, ignoring: .init())
        XCTAssertEqual(report.sizes.count, 4)
        XCTAssertEqual(report.sizes["All profiles · Website data"], FileItem.capture(web)?.allocated)
        XCTAssertEqual(report.sizes["Default · History"], FileItem.capture(history)?.allocated)
        XCTAssertEqual(report.sizes["\(id) · History"], FileItem.capture(profile)?.allocated)
        XCTAssertEqual(report.skipped, 0)
        XCTAssertFalse(CoveCore.Scanner(home: home).permitsMove(from: root, scope: .cleanup))
        XCTAssertTrue(try storage.scan { _ in false }.items.isEmpty)
        let item = try XCTUnwrap(ToolItem.capture(root, label: "Safari"))
        let receipts = storage.clean([item], isRunning: { _ in false }) { _ in XCTFail("Safari cache moved"); return nil }
        XCTAssertEqual(receipts.compactMap(\.failure).count, 1)
    }

    func testSiteAndHistoryEstimatesSkipIgnoredLinkedAndUnknownProfiles() throws {
        let home = try fixture()
        let storage = BrowserStorage(home: home)
        let chromeBrowser = try XCTUnwrap(BrowserStorage.supported.first { $0.name == "Google Chrome" })
        let firefoxBrowser = try XCTUnwrap(BrowserStorage.supported.first { $0.firefox })
        let support = "Library/Application Support"
        let cookies = try store(home, "\(support)/\(chrome)/Network/Cookies")
        let history = try store(home, "\(support)/Google/Chrome/Profile 2/History")
        let ignored = try store(home, "\(support)/\(chrome)/IndexedDB/private.example/data")
        let places = try store(home, "\(support)/\(firefox)/places.sqlite")
        try store(home, "\(support)/Google/Chrome/Backup/History")
        try store(home, "\(support)/\(chrome)/Login Data")
        let linked = home.appending(path: "\(support)/Google/Chrome/Profile 4", directoryHint: .isDirectory)
        try fm.createSymbolicLink(at: linked, withDestinationURL: history.deletingLastPathComponent())
        let report = try storage.measure(chromeBrowser, ignoring: IgnoreList(paths: [ignored.path]))
        XCTAssertEqual(report.sizes.count, 2)
        XCTAssertEqual(report.sizes["Default · Cookies"], FileItem.capture(cookies)?.allocated)
        XCTAssertEqual(report.sizes["Profile 2 · History and download list"], FileItem.capture(history)?.allocated)
        XCTAssertEqual(report.skipped, 2)
        let mozilla = try storage.measure(firefoxBrowser, ignoring: .init())
        XCTAssertEqual(mozilla.sizes.count, 1)
        XCTAssertEqual(mozilla.sizes["abcd1234.default-release · History and bookmarks"], FileItem.capture(places)?.allocated)
    }

    func testDocumentReviewReadsOnlyEligibleDirectChildrenAndDropsInvalidDates() throws {
        let home = try fixture()
        let doc = try store(home, "Documents/notes.pdf")
        let excluded = try store(home, "Documents/excluded")
        let future = try store(home, "Documents/future")
        try store(home, "Documents/Project/secret.txt")
        try store(home, "Documents/.private")
        try fm.createSymbolicLink(at: home.appending(path: "Documents/link"), withDestinationURL: excluded)
        var scanner = CoveCore.Scanner(home: home)
        scanner.ignored.insert(excluded)
        let date = Date.now.addingTimeInterval(-60)
        let matches = try scanner.recentDocuments { url in
            XCTAssertTrue(url == doc || url == future)
            return url == doc ? date : .distantFuture
        }
        XCTAssertEqual(matches, [doc: date])
    }
}

extension BrowserStorageTests {
    func testOpenBrowserCacheStaysInPlaceEvenWhenBrowserIsClosed() throws {
        let home = try fixture()
        let storage = BrowserStorage(home: home)
        let folder = try cache(home, "\(chrome)/Cache/Cache_Data")
        let items = try storage.scan { _ in false }.items
        let file = folder.appending(path: "artifact")
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        let results = storage.clean(items, isRunning: { _ in false }) { _ in
            XCTFail("Open cache moved")
            return nil
        }
        XCTAssertEqual(results.first?.fileUseFailure, .inUse)
        XCTAssertTrue(fm.fileExists(atPath: file.path))
    }
}
