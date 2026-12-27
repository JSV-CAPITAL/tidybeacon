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

    func testDesktopRulesRequireExactGeneratedLayoutAndBlockRunningRenderer() throws {
        let home = try fixture()
        let store = AdvancedStorage(home: home, now: { .now + 31 * 86_400 })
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
