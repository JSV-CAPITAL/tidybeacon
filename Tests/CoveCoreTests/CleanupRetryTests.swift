import Foundation
import XCTest
@testable import CoveCore

final class CleanupRetryTests: XCTestCase {
    private func sample() throws -> (URL, [ToolItem], [ActivityRecord]) {
        let home = try fixture()
        let fm = FileManager.default
        for folder in ["Library/Application Support", "Downloads"] {
            try fm.createDirectory(at: home.appending(path: folder), withIntermediateDirectories: true)
        }
        for name in ["first", "second", "last"] {
            try Data(name.utf8).write(to: home.appending(path: "Downloads/\(name).pkg.crdownload"))
        }
        let storage = AdvancedStorage(home: home, now: { Date.now.addingTimeInterval(31 * 86_400) }, simulatorData: { nil })
        let items = try storage.scan(includeManaged: false).entries.compactMap(\.selection)
        guard items.count == 3 else { throw CocoaError(.fileReadUnknown) }
        let results: [ActivityRecord] = [.tool(.held(items[0], .timedOut)), .tool(.held(items[1], .deferred)),
                                         .tool(.held(items[2], .inUse))]
        return (home, items, results)
    }

    private func review(_ group: CleanupRetry, home: URL, ignored: IgnoreList = .init()) throws -> [ToolItem] {
        let apps = Applications(home: home, applications: home.appending(path: "Apps"))
        let review = try group.review(ignoring: ignored, history: nil, applications: apps, isRunning: { _ in false },
                                     isKnown: { _ in false }, now: { Date.now.addingTimeInterval(31 * 86_400) })
        if case .files(.advanced, let items) = review { return items }
        return []
    }

    func testRelaunchPartialRetryDismissAndExpiry() async throws {
        let (home, items, results) = try sample()
        var history = await ActivityHistory.load(home: home)
        history = await history.adding(results, retries: CleanupRetry.files(.advanced, items, results: results))
        history = await history.adding([.init(.upgrade, title: "Unrelated operation")])
        history = await ActivityHistory.load(home: home)
        XCTAssertNil(history.warning)
        let group = try XCTUnwrap(history.cleanupRetries.first)
        XCTAssertEqual(group.items.map(\.reason), [.timedOut, .deferred, .inUse])
        let single = try XCTUnwrap(group.selecting(results[1].id))
        XCTAssertEqual(try review(single, home: home), [items[1]])
        XCTAssertEqual(try review(group, home: home, ignored: IgnoreList(paths: [items[0].url.path])), Array(items.dropFirst()))
        let success = ActivityRecord.tool(ToolReceipt(item: items[1], failure: nil))
        history = await history.adding([success])
        let held: [ActivityRecord] = [.tool(.held(items[0], .permission))]
        history = await history.adding(held, retries: CleanupRetry.files(.advanced, items, results: held))
        history = await ActivityHistory.load(home: home)
        XCTAssertEqual(history.cleanupRetries.flatMap(\.items).map(\.id), [held[0].id, results[2].id])
        history = await history.dismissingRetries([held[0].id])
        history = await ActivityHistory.load(home: home)
        XCTAssertEqual(history.cleanupRetries.flatMap(\.items).map(\.id), [results[2].id])
        history = await ActivityHistory.load(home: home, now: .now.addingTimeInterval(7 * 86_400 + 1))
        XCTAssertTrue(history.cleanupRetries.isEmpty)
        XCTAssertEqual(history.records.count, 6)
        history = try await history.cleared()
        XCTAssertTrue(history.records.isEmpty)
        XCTAssertTrue(items.allSatisfy { $0.isCurrent() })
    }

    func testReplacementAndDamagedRetryHintsCannotAuthorizeChangesOrHideHistory() async throws {
        let (home, items, results) = try sample()
        var history = await ActivityHistory.load(home: home)
        history = await history.adding(results, retries: CleanupRetry.files(.advanced, items, results: results))
        history = await ActivityHistory.load(home: home)
        let group = try XCTUnwrap(history.cleanupRetries.first)
        try Data("replacement".utf8).write(to: items[0].url, options: .atomic)
        XCTAssertEqual(try review(group, home: home), Array(items.dropFirst()))
        let old = home.appending(path: "Original")
        try FileManager.default.moveItem(at: home.appending(path: "Downloads"), to: old)
        try FileManager.default.createSymbolicLink(at: home.appending(path: "Downloads"), withDestinationURL: old)
        XCTAssertTrue(try review(group, home: home).isEmpty)
        let file = home.appending(path: "Library/Application Support/DiskCove/Activity.json")
        var archive = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        archive["retryQueue"] = ["malformed"]
        try JSONSerialization.data(withJSONObject: archive).write(to: file)
        history = await ActivityHistory.load(home: home)
        XCTAssertNil(history.warning)
        XCTAssertEqual(history.records.count, results.count)
        XCTAssertTrue(history.cleanupRetries.isEmpty)
    }
}
