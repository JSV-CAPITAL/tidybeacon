import Foundation
import XCTest
@testable import CoveCore

final class SmartCleanupTests: XCTestCase {
    private let chrome = "Library/Caches/Google/Chrome/Default/Cache/Cache_Data"
    private let modules = "Library/Developer/Xcode/DerivedData/ModuleCache.noindex"

    private func mail(in home: URL) -> MailDownloads {
        MailDownloads(home: home, now: { Date(timeIntervalSinceNow: 35 * 86_400) })
    }

    private func prepare() throws -> (URL, SmartCleanup) {
        let home = try fixture()
        let fm = FileManager.default
        let old = Date(timeIntervalSinceNow: -45 * 86_400)
        let attachment = "Library/Containers/com.apple.mail/Data/Library/Mail Downloads/\(UUID())/document.pdf"
        let paths = ["Library/Logs/example.log", "Library/Caches/Example/thumbnail", "Downloads/Installer.dmg",
                     "Downloads/image.png", "Downloads/copy.png", chrome + "/item", modules + "/object", attachment]
        for (index, path) in paths.enumerated() {
            let file = home.appending(path: path)
            try fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(repeating: UInt8(index == 4 ? 3 : index), count: 16_384).write(to: file)
            try fm.setAttributes([.modificationDate: index == 4 ? Date() : old], ofItemAtPath: file.path)
        }
        try fm.setAttributes([.modificationDate: old], ofItemAtPath: home.appending(path: modules).path)
        let report = try CoveCore.Scanner(home: home).smartScan()
        let browser = try BrowserStorage(home: home).scan { _ in false }
        let downloads = try mail(in: home).scan { _ in false }
        return try (home, SmartCleanup(smart: report, browsers: browser.items + browser.items, mail: downloads.items))
    }

    func testReviewSearchesOnlyEligibleRowsAndSortsByCapturedMetadata() async throws {
        let (home, cleanup) = try prepare()
        let index = try await CareReviewIndex(sections: cleanup.sections + cleanup.sections, ignoring: .init())
        let all = try await index.results(for: .init())
        XCTAssertEqual(all.count, cleanup.count)
        XCTAssertEqual(Set(all.map(\.id)).count, cleanup.count)
        for keeper in all.compactMap(\.item.keeper) {
            XCTAssertFalse(all.contains { $0.id == keeper.url })
        }
        let name = try await index.results(for: .init(search: "  THUMBnaIL "))
        XCTAssertEqual(name.map(\.id.lastPathComponent), ["thumbnail"])
        let path = try await index.results(for: .init(search: "/Library/Logs/"))
        XCTAssertEqual(path.map(\.id.lastPathComponent), ["example.log"])
        let marked = try XCTUnwrap(name.first)
        let retained = try XCTUnwrap(path.first)
        let selected = [marked.id: marked.item.bytes, retained.id: retained.item.bytes]
        let visible = try await index.review(.init(category: .logs), picks: selected, anchor: retained.id)
        XCTAssertEqual(visible.offset, 0)
        XCTAssertEqual(visible.hidden, 1)
        let reset = try await index.review(.init(), picks: selected, anchor: home)
        XCTAssertNil(reset.offset)
        XCTAssertEqual(reset.hidden, 0)
        let app = try await index.results(for: .init(category: .xcode, search: "xCode"))
        XCTAssertEqual(app.map(\.source), ["Xcode"])
        let missing = try await index.results(for: .init(category: .logs, search: "thumbnail"))
        XCTAssertTrue(missing.isEmpty)
        let byName = try await index.results(for: .init(order: .name))
        let names = byName.map(\.id.lastPathComponent)
        XCTAssertEqual(names, names.sorted { $0.localizedStandardCompare($1) == .orderedAscending })
        let largest = try await index.results(for: .init(order: .size))
        XCTAssertEqual(largest.map(\.item.bytes), all.map(\.item.bytes).sorted(by: >))
        let oldest = try await index.results(for: .init(order: .age))
        XCTAssertEqual(oldest.compactMap(\.modified), all.compactMap(\.modified).sorted())
        XCTAssertTrue(FileManager.default.fileExists(atPath: home.appending(path: "Library/Logs/example.log").path))
    }

    func testLiveSearchAddsConsecutivePagesWithoutResurrectingExcludedOrDuplicateRows() async throws {
        let (_, cleanup) = try prepare()
        let pages = cleanup.sections + cleanup.sections
        let first = try XCTUnwrap(pages.first?.items.first)
        let excluded = try XCTUnwrap(cleanup.sections.last?.items.last)
        var rules = IgnoreList()
        rules.insert(excluded.url)
        let index = try await CareReviewIndex(sections: [pages[0]], ignoring: rules)
        let selected = [first.url: first.bytes]
        let initial = try await index.review(.init(), picks: selected, anchor: first.url)
        XCTAssertEqual(initial.offset, 0)
        do {
            try await index.append(pages.dropFirst(2))
            XCTFail("Out of order pages")
        } catch CareRetryError.settingsChanged {}
        try await index.append(pages.dropFirst())
        for order in CareReviewIndex.Order.allCases {
            let next = try await index.review(.init(order: order), picks: selected, anchor: first.url)
            XCTAssertEqual(next.hidden, 0)
            XCTAssertEqual(next.rows.count, cleanup.count - 1)
            XCTAssertEqual(next.rows[try XCTUnwrap(next.offset)].id, first.url)
            XCTAssertFalse(next.rows.contains { $0.id == excluded.url })
        }
        let empty = try await index.review(.init(search: "Nothing matches this"), picks: selected, anchor: first.url)
        XCTAssertTrue(empty.rows.isEmpty)
        XCTAssertEqual(empty.hidden, 1)
        XCTAssertNil(empty.offset)
    }

    func testLiveReviewMergesSortedPagesAndRetainsStableTiesAcrossEdits() async throws {
        let home = try fixture()
        func page(_ directory: String, _ names: [String]) throws -> SmartCleanup.Section {
            let root = home.appending(path: "Library/Logs/\(directory)")
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            let files = try names.map { name in
                let url = root.appending(path: name)
                try Data(repeating: 1, count: 4096).write(to: url)
                return try XCTUnwrap(FileItem.capture(url))
            }
            let items = SmartCleanup.Entry.files(files)
            return .init(id: .logs, items: items, bytes: items.reduce(0) { $0 + $1.bytes }, home: home)
        }
        let first = try page("One Café", ["Session 20", "Other", "Session 1"])
        let second = try page("Two Cafe", ["Session 20", "Session 3"])
        let all = [first, second]
        let anchor = first.items[0]
        let hidden = first.items[1]
        let selected = [anchor.url: anchor.bytes, hidden.url: hidden.bytes]
        for order in CareReviewIndex.Order.allCases {
            let index = CareReviewIndex(ignoring: .init())
            let prior = try await index.review(.init(search: "sé", order: order), picks: selected,
                                               anchor: anchor.url, including: [first])
            let query = CareReviewIndex.Filter(category: .logs, search: " SESSION ", order: order)
            let merged = try await index.review(query, picks: selected, anchor: anchor.url, including: all)
            let reference = try await CareReviewIndex(sections: all, ignoring: .init())
            let expected = try await reference.results(for: query)
            XCTAssertEqual(merged.rows.map(\.id), expected.map(\.id))
            XCTAssertEqual(merged.rows.count, 4)
            XCTAssertEqual(merged.hidden, 1)
            let oldRow = prior.rows[try XCTUnwrap(prior.offset)]
            XCTAssertTrue(merged.rows[try XCTUnwrap(merged.offset)] === oldRow)
            if order == .name {
                XCTAssertEqual(merged.rows.map(\.id), [first.items[2], second.items[1], anchor, second.items[0]].map(\.url))
            }
            let broadened = try await index.results(for: .init(search: "cafe/", order: order))
            XCTAssertEqual(broadened.count, 5)
            let erased = try await index.review(.init(), picks: selected, anchor: nil, including: all)
            XCTAssertEqual(erased.hidden, 0)
            XCTAssertEqual(erased.rows.map(\.id), all.flatMap(\.items).map(\.url))
        }
    }

    func testCancelledLiveSearchCanResumeOnTheSameIndex() async throws {
        let (_, cleanup) = try prepare()
        let index = CareReviewIndex(ignoring: .init())
        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await index.review(.init(order: .name), picks: [:], anchor: nil, including: cleanup.sections)
        }
        do {
            _ = try await cancelled.value
            XCTFail("Cancelled search should not publish results")
        } catch is CancellationError {}
        let fresh = try await index.review(.init(), picks: [:], anchor: nil, including: cleanup.sections)
        XCTAssertEqual(fresh.rows.map(\.id), cleanup.sections.flatMap(\.items).map(\.url))
    }

    func testSmartRetryOnlyRefreshesSkippedToolItems() throws {
        let (home, cleanup) = try prepare()
        let plan = try XCTUnwrap(cleanup.plan(selecting: Set(cleanup.sections.flatMap(\.items).map(\.url))))
        let item = try XCTUnwrap(plan.sections.first(where: { $0.id == .mail })?.items.first?.tool)
        let groups = CleanupRetry.smart(plan, results: [.tool(.held(item, .permission))])
        XCTAssertEqual(groups.count, 1)
        let group = try XCTUnwrap(groups.first)
        func review(running: Bool) throws -> CleanupRetry.Review? {
            try group.review(ignoring: .init(), history: nil,
                             applications: Applications(home: home, applications: home.appending(path: "Apps")),
                             isRunning: { _ in running }, isKnown: { _ in false },
                             now: { Date(timeIntervalSinceNow: 35 * 86_400) })
        }
        XCTAssertNil(try review(running: true))
        guard case .files(.mail, let fresh) = try review(running: false) else { return XCTFail("Expected Mail") }
        XCTAssertEqual(fresh, [item])
    }

    func testTemporarySmartBlockersRequireFreshToolAndFileChecks() throws {
        let (home, cleanup) = try prepare()
        let selected = cleanup.sections.filter { $0.id != .mail }.flatMap(\.items)
        let plan = try XCTUnwrap(cleanup.plan(selecting: Set(selected.map(\.url))))
        let browser = BrowserStorage(home: home)
        let xcode = XcodeStorage(home: home)
        let results = plan.execute(ignoring: .init(), browsers: browser, xcode: xcode, mail: mail(in: home),
            isRunning: { _ in true }, xcodeIsBusy: { true }, shouldStop: { false }, progress: { _, _ in },
            moveFile: { _ in throw POSIXError(.EBUSY) }, moveFolder: { _ in XCTFail("Busy tool"); return nil })
        let groups = CleanupRetry.smart(plan, results: results)
        XCTAssertEqual(groups.count, 6)
        XCTAssertEqual(CleanupOutcome(results)?.skipped, 6)
        XCTAssertNil(CleanupOutcome(results)?.amount)
        let folders = [home.appending(path: "Downloads", directoryHint: .isDirectory)]
        func check(_ group: CleanupRetry, busy: Bool, enabled: Bool = true) throws -> CleanupRetry.Review? {
            try group.review(ignoring: .init(), history: nil,
                             applications: Applications(home: home, applications: home.appending(path: "Apps")),
                             isRunning: { _ in busy }, isKnown: { _ in false }, xcodeIsBusy: { busy },
                             smartFolders: enabled ? folders : [])
        }
        for group in groups {
            let current = try XCTUnwrap(check(group, busy: false))
            XCTAssertEqual(current.count, 1)
            switch current {
            case .files(.browser, let items):
                XCTAssertEqual(group.items.first?.reason, .browserRunning)
                XCTAssertNil(try check(group, busy: true))
                let held = browser.clean(items, isRunning: { _ in true }) { _ in XCTFail("Reopened browser"); return nil }
                XCTAssertEqual(held.first?.fileUseFailure, .browserRunning)
            case .files(.xcode, let items):
                XCTAssertEqual(group.items.first?.reason, .buildBusy)
                XCTAssertNil(try check(group, busy: true))
                let held = xcode.clean(items, isBusy: { true }) { _ in XCTFail("Build restarted"); return nil }
                XCTAssertEqual(held.first?.fileUseFailure, .buildBusy)
            case .trash(let retry, smart: true):
                XCTAssertEqual(group.items.first?.reason, .moveBusy)
                XCTAssertEqual(retry.files.map(\.url), group.items.map(\.url))
                if retry.files.first?.url.deletingLastPathComponent() == folders.first {
                    XCTAssertNil(try check(group, busy: false, enabled: false))
                }
                XCTAssertNil(retry.execute { _ in }.first?.failure)
            default: XCTFail("Unexpected retry tool")
            }
        }
        try Data("new".utf8).write(to: home.appending(path: chrome + "/item"))
        try Data("new".utf8).write(to: home.appending(path: modules + "/object"))
        for group in groups where group.tool != nil { XCTAssertNil(try check(group, busy: false)) }
    }

    func testOneTotalAcrossSevenCategoriesAndExplicitOptIns() throws {
        let (home, review) = try prepare()
        XCTAssertEqual(review.sections.map(\.id), [.caches, .logs, .copies, .browser, .installers, .xcode, .mail])
        let entries = review.sections.flatMap(\.items)
        XCTAssertEqual(Set(entries.map(\.url)).count, 7)
        XCTAssertEqual(review.count, 7)
        XCTAssertEqual(review.bytes, entries.reduce(0) { $0 + $1.bytes })
        let recommended = review.sections.filter(\.id.recommended).flatMap(\.items)
        let keys = Set(recommended.map(\.url))
        XCTAssertEqual(Set(keys.map(\.lastPathComponent)), ["example.log", "thumbnail"])
        XCTAssertEqual(review.plan(selecting: keys)?.bytes, recommended.reduce(0) { $0 + $1.bytes })
        XCTAssertNil(review.plan(selecting: []))
        XCTAssertNil(review.plan(selecting: keys.union([home.appending(path: "Downloads/image.png")])))
        let plan = try XCTUnwrap(review.plan(selecting: Set(entries.map(\.url))))
        let insights = plan.sections.flatMap { section in section.items.map { section.insight(for: $0) } }
        XCTAssertEqual(insights.map(\.advice), [.remove, .review, .review, .review, .review, .review, .keep])
        XCTAssertTrue(insights.allSatisfy { $0.recovery == .receipt })
        XCTAssertTrue(insights.contains { $0.source.contains("Google Chrome") })
        XCTAssertTrue(plan.conflicts(with: IgnoreList(paths: [home.appending(path: chrome + "/item").path])))
        XCTAssertTrue(plan.conflicts(with: IgnoreList(paths: [home.appending(path: "Downloads/image.png").path])))
    }

    func testMixedPlanMovesAndRecoversEligibleFilesAndFolders() throws {
        let (home, review) = try prepare()
        let fm = FileManager.default
        let bin = home.appending(path: ".Trash", directoryHint: .isDirectory)
        try fm.createDirectory(at: bin, withIntermediateDirectories: false)
        let plan = try XCTUnwrap(review.plan(selecting: Set(review.sections.flatMap(\.items).map(\.url))))
        var progress = [Int]()
        let results = plan.execute(ignoring: .init(), browsers: BrowserStorage(home: home),
            xcode: XcodeStorage(home: home), mail: mail(in: home), isRunning: { _ in false },
            xcodeIsBusy: { false }, shouldStop: { false }, progress: { n, _ in progress.append(n) },
            moveFile: { url in
                try TrashRecovery.record(url, bin: bin) {
                    let dest = bin.appending(path: $0.lastPathComponent)
                    try fm.moveItem(at: $0, to: dest)
                    return dest
                }
            }, moveFolder: { url in
                let dest = bin.appending(path: url.lastPathComponent, directoryHint: .isDirectory)
                try fm.moveItem(at: url, to: dest)
                return dest
            })
        XCTAssertEqual(progress, progress.sorted())
        XCTAssertEqual(progress.last, 7)
        XCTAssertEqual(results.compactMap(\.failure), [])
        XCTAssertEqual(CleanupOutcome(results)?.amount, review.bytes)
        XCTAssertTrue(fm.fileExists(atPath: home.appending(path: "Downloads/image.png").path))
        let restores = results.compactMap(\.recovery)
        XCTAssertEqual(restores.count, 7)
        XCTAssertEqual(restores.filter(\.isFolder).count, 2)
        for item in restores where item.isFolder {
            if item.original.lastPathComponent == "ModuleCache.noindex" {
                XCTAssertThrowsError(try item.checkAndRestore(move: false, xcodeBusy: { true }))
            }
            try item.checkAndRestore(move: true, isRunning: { _ in false }, xcodeBusy: { false })
        }
        XCTAssertEqual(TrashRecovery.restore(restores.filter { !$0.isFolder }, ignoring: .init()).filter { !$0.failed }.count, 5)
        XCTAssertTrue(restores.allSatisfy { fm.fileExists(atPath: $0.original.path) })
    }

    func testChangedKeeperBusyToolsAndIgnoredFileStayInPlace() throws {
        let (home, review) = try prepare()
        let selected = review.sections.filter { $0.id != .logs && $0.id != .caches }.flatMap(\.items)
        let plan = try XCTUnwrap(review.plan(selecting: Set(selected.map(\.url))))
        try Data("changed".utf8).write(to: home.appending(path: "Downloads/image.png"))
        let ignore = IgnoreList(paths: [home.appending(path: "Downloads/Installer.dmg").path])
        let results = plan.execute(ignoring: ignore, browsers: BrowserStorage(home: home),
            xcode: XcodeStorage(home: home), mail: mail(in: home), isRunning: { _ in true },
            xcodeIsBusy: { true }, shouldStop: { false }, progress: { _, _ in },
            moveFile: { _ in XCTFail("Protected file"); return nil }, moveFolder: { _ in XCTFail("Busy folder"); return nil })
        XCTAssertEqual(results.filter(\.failed).count, 5)
        XCTAssertNil(CleanupOutcome(results)?.amount)
    }

    func testStoppingBetweenItemsKeepsAccurateOutcome() throws {
        let (home, review) = try prepare()
        let plan = try XCTUnwrap(review.plan(selecting: Set(review.sections.flatMap(\.items).map(\.url))))
        for allowed in [0, 1, 4, 5] {
            var handled = 0
            let results = plan.execute(ignoring: .init(), browsers: BrowserStorage(home: home),
                xcode: XcodeStorage(home: home), mail: mail(in: home), isRunning: { _ in false },
                xcodeIsBusy: { false }, shouldStop: { handled >= allowed }, progress: { _, _ in },
                moveFile: { _ in handled += 1; return nil }, moveFolder: { _ in handled += 1; return nil })
            let outcome = try XCTUnwrap(CleanupOutcome(results, skipped: plan.count - results.count))
            XCTAssertEqual(outcome.skipped, 7 - allowed)
            XCTAssertEqual(outcome.completed, allowed)
            XCTAssertEqual(outcome.failed, 0)
        }
    }
}
