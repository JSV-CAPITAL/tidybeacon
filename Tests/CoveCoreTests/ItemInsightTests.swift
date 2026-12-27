import Foundation
import XCTest
@testable import CoveCore

final class ItemInsightTests: XCTestCase {
    func testCreatorHintsRejectURLsAndControlCharacters() {
        XCTAssertEqual(Downloads.Source.appLabel("  Pages  "), "Pages")
        for label in ["https://example.org", "Name\nKeep", "Editor\u{202E}Fake", String(repeating: "A", count: 81)] {
            XCTAssertNil(Downloads.Source.appLabel(label))
        }
    }

    func testOnlyTypedOldCacheCanSuggestRemovalAndChangedFilesLoseTheirHint() throws {
        let home = try fixture()
        let fm = FileManager.default
        let folder = "Library/Caches/org.example.Editor/"
        let original = home.appending(path: folder + "thumb.dat")
        let lookalike = home.appending(path: "Downloads/" + folder + "thumb.dat")
        for url in [original, lookalike] {
            try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("sample".utf8).write(to: url)
            try fm.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -35 * 86_400)], ofItemAtPath: url.path)
        }
        let report = try CoveCore.Scanner(home: home).scan(.cleanup)
        let file = try XCTUnwrap(report.groups.first?.files.first)
        let advice = report.insight(for: file, kind: .caches)
        XCTAssertEqual(advice.advice, .remove)
        XCTAssertEqual(advice.bundleHint, "org.example.Editor")
        XCTAssertEqual(report.insight(for: file).advice, .keep)
        let personal = try XCTUnwrap(FileItem.capture(lookalike))
        XCTAssertEqual(report.insight(for: personal, kind: .caches).advice, .keep)
        try Data("replacement".utf8).write(to: original, options: .atomic)
        let changed = report.insight(for: file, kind: .caches)
        XCTAssertEqual(changed.advice, .keep)
        XCTAssertNil(changed.bundleHint)
    }

    func testProtectedAndUnsupportedItemsNeverPromisePutBack() throws {
        let item = ToolItem(url: try fixture(), bytes: nil, label: "Logs")
        XCTAssertEqual(ItemInsight.advanced(.backup, selection: nil).recovery, .protected)
        XCTAssertEqual(ItemInsight.advanced(.npm, selection: item).recovery, .finder)
        for tool in [ItemInsight.Tool.assistant, .browser, .xcode, .leftover, .model] {
            XCTAssertEqual(ItemInsight.tool(item, in: tool).recovery, .finder)
        }
    }
}
