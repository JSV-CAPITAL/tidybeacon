import Foundation
import XCTest
@testable import CoveCore

final class CleanupRulesTests: XCTestCase {
    private let fm = FileManager.default

    @discardableResult
    private func write(_ home: URL, _ path: String, _ contents: Data = Data(repeating: 42, count: 8192)) throws -> URL {
        let file = home.appending(path: path, directoryHint: .notDirectory)
        try fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try contents.write(to: file)
        try fm.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -40 * 86_400)], ofItemAtPath: file.path)
        return file
    }

    private func reject<T>(_ url: URL) -> T? {
        XCTFail("Unexpected move of \(url.lastPathComponent)")
        return nil
    }

    func testEditorCachesRequireOwnerAndGeneratedLayout() throws {
        for (folder, id) in [("VSCodium", "com.vscodium"), ("VSCodium - Insiders", "com.vscodium.VSCodiumInsiders"),
                             ("Code - OSS", "com.visualstudio.code.oss")] {
            let home = try fixture()
            let store = AdvancedStorage(home: home, now: { .now + 31 * 86400 })
            let path = "Library/Application Support/\(folder)/GPUCache/"
            try write(home, "Library/Application Support/\(folder)2/GPUCache/index")
            try write(home, "Library/Application Support/\(folder)2/GPUCache/data_0")
            try SignedCacheFixture.create(home, folder: folder, id: id)
            let report = try store.scan(includeManaged: false) { _ in false }
            XCTAssertEqual(report.applications.map(\.id), [folder])
            let item = try XCTUnwrap(report.entries.first?.selection)
            XCTAssertTrue(try store.scan(ignoring: IgnoreList(paths: [item.url.path])) { _ in false }.entries.isEmpty)
            XCTAssertTrue(try AdvancedStorage(home: home).scan { _ in false }.entries.isEmpty)
            XCTAssertNotNil(store.clean([item], ignoring: .init(), isRunning: { $0 == id + ".helper.GPU" },
                                        moveFile: reject, moveFolder: reject).first?.failure)
            for name in ["session.sqlite", "tokens.json", "document.txt"] { try write(home, path + name) }
            XCTAssertTrue(try store.scan { _ in false }.entries.isEmpty)
            XCTAssertNotNil(store.clean([item], ignoring: .init(), isRunning: { _ in false },
                                        moveFile: reject, moveFolder: reject).first?.failure)
        }
    }

    func testDesktopRulesRequireExactGeneratedLayoutAndBlockRunningRenderer() throws {
        let home = try fixture()
        let store = AdvancedStorage(home: home, now: { .now + 31 * 86_400 })
        try SignedCacheFixture.create(home, folder: "Figma", id: "com.figma.Desktop", cache: false)
        let path = "Library/Application Support/Figma/Code Cache/js/"
        let marker = try write(home, path + "index")
        try write(home, path + "index-dir/the-real-index")
        try write(home, path + "0123456789abcdef_0")
        try write(home, "Library/Application Support/Figma/Code Cache/wasm/index")
        let items = try store.scan { _ in false }.entries
        XCTAssertEqual(items.count, 1)
        let entry = try XCTUnwrap(items.first)
        let item = try XCTUnwrap(entry.selection)
        XCTAssertEqual(item.url, marker.deletingLastPathComponent())
        XCTAssertEqual(ItemInsight.advanced(entry.kind, selection: item).confidence, .high)
        let running: @Sendable (String) -> Bool = { $0 == "com.figma.Desktop.helper.Renderer" }
        XCTAssertTrue(try store.scan(isRunning: running).entries.isEmpty)
        XCTAssertNotNil(store.clean([item], ignoring: .init(), isRunning: running,
                                   moveFile: reject, moveFolder: reject).first?.failure)
        try write(home, path + "design.fig")
        XCTAssertTrue(try store.scan { _ in false }.entries.isEmpty)
    }

    func testPreferencesAreLocalProtectedAndNeverEnterSmartScan() throws {
        let home = try fixture()
        let store = AdvancedStorage(home: home, registered: { $0 != "notion.id" })
        let valid = try PropertyListEncoder().encode(["theme": "dark"])
        let bad = try write(home, "Library/Preferences/com.figma.Desktop.plist", Data("not a plist {".utf8))
        let absent = try write(home, "Library/Preferences/notion.id.plist", valid)
        try write(home, "Library/Preferences/com.postmanlabs.mac.plist", valid)
        try write(home, "Library/Preferences/com.apple.Finder.plist")
        try write(home, "Library/Preferences/md.obsidian.plist", Data(repeating: 0, count: 1_048_577))
        let linked = home.appending(path: "Library/Preferences/com.microsoft.VSCode.plist")
        try fm.createSymbolicLink(at: linked, withDestinationURL: bad)
        let entries = try store.scan { _ in false }.entries
        XCTAssertEqual(Set(entries.compactMap(\.url)), [absent, bad])
        XCTAssertEqual(entries.first { $0.url == absent }?.kind, .unregistered)
        XCTAssertEqual(entries.first { $0.url == bad }?.kind, .preference)
        XCTAssertTrue(entries.allSatisfy { $0.selection == nil && $0.kind.confidence == .limited })
        XCTAssertTrue(try store.scan(includeManaged: false) { _ in false }.entries.isEmpty)
        XCTAssertTrue(try store.scan(ignoring: IgnoreList(paths: [bad.path])) { $0 == "notion.id" }.entries.isEmpty)
        let injected = try XCTUnwrap(ToolItem.capture(bad, label: "Preferences"))
        XCTAssertNotNil(store.clean([injected], ignoring: .init(), isRunning: { _ in false },
                                   moveFile: reject, moveFolder: reject).first?.failure)
    }

    func testDesktopInventoryAndSmartScanAgreeWithoutDuplicatingPaths() throws {
        let home = try fixture()
        let storage = AdvancedStorage(home: home, now: { .now + 31 * 86_400 })
        let apps = AppRecovery.inventory(home)
        XCTAssertEqual(storage.desktopCaches.count, 36)
        for cache in storage.desktopCaches {
            let related = apps.related(cache.bundle)
            XCTAssertEqual(related.filter { $0.0 == cache.url }.count, 1)
            XCTAssertFalse(apps.related(cache.bundle, includeNamed: false).contains { $0.0 == cache.url })
        }
        try SignedCacheFixture.create(home, folder: "Code", id: "com.microsoft.VSCode", cache: false)
        let path = "Library/Application Support/Code/GPUCache/"
        try write(home, path + "index")
        let gpu = try write(home, path + "data_0").deletingLastPathComponent()
        let entries = try storage.scan(includeManaged: false) { _ in false }.entries
        let smart = try SmartCleanup(smart: CoveCore.Scanner(home: home).smartScan(), browsers: [], mail: [], advanced: entries + entries)
        XCTAssertEqual(smart.sections.flatMap(\.items).map(\.url), [gpu])
        XCTAssertEqual(smart.bytes, try ToolItem.allocatedSize(gpu))
        XCTAssertTrue(try AdvancedStorage(home: home).scan(includeManaged: false) { _ in false }.entries.isEmpty)
        try write(home, path + "0123456789abcdef_0")
        XCTAssertTrue(try storage.scan(includeManaged: false) { _ in false }.entries.isEmpty)
    }

    func testDesktopCacheMoveAndRecoveryRequireSameSupportFolder() throws {
        let home = try fixture()
        let storage = AdvancedStorage(home: home, now: { .now + 31 * 86_400 })
        try SignedCacheFixture.create(home, folder: "Figma", id: "com.figma.Desktop", cache: false)
        let path = "Library/Application Support/Figma/Code Cache/js/"
        try write(home, path + "index")
        try write(home, path + "index-dir/the-real-index")
        let cache = try XCTUnwrap(storage.scan { _ in false }.entries.first?.selection)
        let parent = cache.url.deletingLastPathComponent()
        let support = parent.deletingLastPathComponent()
        func swap() throws {
            let earlier = home.appending(component: UUID().uuidString, directoryHint: .isDirectory)
            try fm.moveItem(at: support, to: earlier)
            try fm.createDirectory(at: support, withIntermediateDirectories: false)
            try fm.moveItem(at: earlier.appending(path: "Code Cache"), to: parent)
        }
        try swap()
        XCTAssertFalse(cache.isCurrent())
        XCTAssertNotNil(storage.clean([cache], ignoring: .init(), isRunning: { _ in false },
                                      moveFile: reject, moveFolder: reject).first?.failure)
        let fresh = try XCTUnwrap(storage.scan { _ in false }.entries.first?.selection)
        let bin = home.appending(path: ".Trash", directoryHint: .isDirectory)
        try fm.createDirectory(at: bin, withIntermediateDirectories: true)
        let receipts = storage.clean([fresh], ignoring: .init(), isRunning: { _ in false }, moveFile: reject) { url in
            let to = bin.appending(path: "renamed", directoryHint: .isDirectory)
            try self.fm.moveItem(at: url, to: to)
            return to
        }
        let ticket = try XCTUnwrap(receipts.first?.recovery)
        try ticket.checkAndRestore(move: false, isRunning: { _ in false })
        try swap()
        XCTAssertThrowsError(try ticket.checkAndRestore(move: true, isRunning: { _ in false }))
        XCTAssertTrue(fm.fileExists(atPath: ticket.trashed.path))
    }

    func testPackagePatternsMatchOnlyInsideTheirRoots() throws {
        let home = try fixture()
        let hash = String(repeating: "f", count: 64)
        let log = try write(home, ".npm/_logs/2026-02-18T22_09_33_123Z-debug-0.log")
        let brew = try write(home, "Library/Caches/Homebrew/downloads/\(hash)--setup.tar.gz.incomplete")
        let rust = try write(home, ".rustup/downloads/\(hash).partial")
        try write(home, ".npm/_logs/notes.log")
        try write(home, ".rustup/downloads/\(hash)")
        try write(home, ".rustup/downloads/Personal.partial")
        try write(home, "Library/Caches/Homebrew/downloads/setup.tar.gz.incomplete")
        try write(home, "Downloads/\(hash).partial")
        XCTAssertTrue(try AdvancedStorage(home: home).scan().entries.isEmpty)
        let store = AdvancedStorage(home: home, now: { .now + 31 * 86_400 })
        let results = try store.scan(includeManaged: false).entries
        XCTAssertEqual(Set(results.compactMap(\.selection).map(\.url)), [log, brew, rust])
        XCTAssertEqual(results.first { $0.url == log }?.kind, .npmLog)
        XCTAssertEqual(results.first { $0.url == rust }?.kind.confidence, .moderate)
        XCTAssertFalse(try CoveCore.Scanner(home: home).scan(.cleanup).groups.flatMap(\.files).contains { $0.url == brew })
    }

    func testQuickCleanupProtectsActiveAppsCatalogFoldersAndSensitiveFiles() throws {
        let home = try fixture()
        let scanner = CoveCore.Scanner(home: home)
        let running = home.appending(path: "Library/Caches/org.example.Editor/subfolder")
        XCTAssertTrue(CleanupRules.protects(running, home: home) { $0 == "org.example.Editor" })
        XCTAssertFalse(CleanupRules.protects(running, home: home) { _ in false })
        for path in ["Caches/Figma/data", "Logs/com.microsoft.VSCodeInsiders/archive.log", "Caches/Notion/preview"] {
            let file = try write(home, "Library/" + path)
            XCTAssertFalse(scanner.permitsMove(from: file.deletingLastPathComponent(), scope: .cleanup))
        }
        for name in ["account.pem", "login.keychain-db", "document.pdf", "vault.kdbx"] {
            try write(home, "Library/Caches/Other/\(name)")
        }
        let allowed = try write(home, "Library/Caches/Other/preview")
        XCTAssertEqual(try scanner.scan(.cleanup).groups.flatMap(\.files).map(\.url), [allowed])
    }
}
