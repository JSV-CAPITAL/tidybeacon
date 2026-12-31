import Foundation
import XCTest
@testable import CoveCore

final class ExplorerReviewIndexTests: XCTestCase {
    private func setup() throws -> (CoveCore.Scanner, URL) {
        let home = try fixture()
        let root = home.appending(path: "Documents", directoryHint: .isDirectory)
        for folder in [root, home.appending(path: "Library/Application Support")] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        return (CoveCore.Scanner(home: home), root)
    }

    @discardableResult
    private func write(_ folder: URL, _ name: String, age: Int = 60) throws -> URL {
        let url = folder.appending(path: name)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(repeating: 7, count: 4096).write(to: url)
        let modified = Date(timeIntervalSinceNow: -Double(age) * 86_400)
        try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: url.path)
        return url
    }

    private var all: FileQuery {
        var query = FileQuery()
        query.filter = .all
        query.filter.requireBoth = true
        return query
    }

    func testLargeQueueReopensInBoundedUnapprovedPages() async throws {
        let (scanner, root) = try setup()
        for i in 0..<4101 { try write(root, "item\(i).txt") }
        let folder = try scanner.explore(root).reviewFolder(root)
        let picked = try await folder.propose(.select, query: all, category: .all, order: .path,
            chosen: .init(), prior: .init(), capacity: BulkCleanup.explorerCapacity, using: scanner)
        XCTAssertEqual(picked.selection.count, 4101)
        let initial = await ActivityHistory.load(home: scanner.home)
        _ = try await initial.queuingExplorer(picked.selection, using: scanner)
        let reopened = await ActivityHistory.load(home: scanner.home)
        let batch = try XCTUnwrap(reopened.remaining.first)
        XCTAssertEqual(batch.remaining, 4101)
        let first = try await folder.page(query: all, category: .all, order: .path, number: 0, using: scanner)
        var overlap = ExplorerSelection()
        for row in first.rows.prefix(2) { XCTAssertTrue(row.mark(in: &overlap)) }
        do {
            _ = try await reopened.queuingExplorer(overlap, using: scanner)
            XCTFail("Already queued paths must not be re-enqueued")
        } catch SupportFile.Failure.stale {}
        XCTAssertEqual(batch.completed + batch.uncertain, 0)
        let group = try XCTUnwrap(batch.groups.first)
        XCTAssertFalse(reopened.containsRemaining(group))
        XCTAssertEqual(batch.estimate.unknown, 0)
        XCTAssertEqual(batch.estimate.bytes, picked.selection.bytes)
        var filter = CleanupRetry.QueueFilter()
        filter.source = .apps
        XCTAssertNil(group.matching(filter))
        filter.source = .explorer
        filter.order = .name
        filter.search = "item41"
        let filtered = try XCTUnwrap(group.matching(filter))
        XCTAssertEqual(filtered.items.first?.url.lastPathComponent, "item41.txt")
        XCTAssertTrue(filtered.items.allSatisfy { $0.url.lastPathComponent.hasPrefix("item41") })
        XCTAssertTrue(filtered.pages.allSatisfy(reopened.containsRemaining))
        XCTAssertEqual(group.count, 4101)
        XCTAssertEqual(group.pages.map(\.count), Array(repeating: 100, count: 41) + [1])
        XCTAssertTrue(group.pages.allSatisfy(reopened.containsRemaining))
        XCTAssertTrue(reopened.records.isEmpty)
        let item = try XCTUnwrap(group.items.first)
        try Data([1]).write(to: item.url, options: .atomic)
        let checked = try await picked.selection.recheck(using: scanner)
        XCTAssertEqual(checked.current.count, 4100)
        XCTAssertFalse(checked.current.contains(item.url))
        _ = await reopened.dismissingRemaining(item.id)
        let after = await ActivityHistory.load(home: scanner.home)
        XCTAssertEqual(after.remaining.first?.remaining, 4100)
        XCTAssertFalse(after.containsRemaining(group.pages[0]))
    }

    func testCrossPageProposalKeepsHiddenMarksRespectsCapacityAndSkipsReplacements() async throws {
        let (scanner, root) = try setup()
        let files = try (0..<205).map { try write(root, String(format: "match%03d.txt", $0)) }
        let other = try write(root, "outside.txt")
        var review = try scanner.explore(root).reviewFolder(root, limit: 71)
        while review.limited { review = try await review.continuing(using: scanner) }
        let page = try await review.page(query: all, category: .all, order: .path, number: 2, using: scanner)
        var chosen = ExplorerSelection()
        XCTAssertTrue(try XCTUnwrap(page.rows.first { $0.id == other }).mark(in: &chosen))
        var prior = ExplorerSelection()
        XCTAssertTrue(try XCTUnwrap(page.rows.first).mark(in: &prior))
        try Data([0]).write(to: files[1], options: .atomic)
        var query = all
        query.search = "match0"
        let partial = try await review.propose(.select, query: query, category: .all, order: .name,
                                               chosen: chosen, prior: prior, capacity: 5, using: scanner)
        XCTAssertEqual(partial.selection.urls, [other, files[0], files[2], files[3]])
        XCTAssertEqual(partial.deferred, 96)
        XCTAssertEqual(partial.unavailable, 1)
        query.search = "match"
        let inverse = try await review.propose(.invert, query: query, category: .all, order: .name,
                                               chosen: partial.selection, prior: prior, capacity: 4096, using: scanner)
        XCTAssertEqual(inverse.outsideFilter, 1)
        XCTAssertEqual(inverse.added, 200)
        XCTAssertEqual(inverse.removed, 3)
        XCTAssertTrue(inverse.selection.urls.isDisjoint(with: prior.urls))
        let clear = try await review.propose(.deselect, query: query, category: .all, order: .path,
                                             chosen: inverse.selection, prior: prior, capacity: 4096, using: scanner)
        XCTAssertEqual(clear.selection.urls, [other])
    }

    func testLateLargestAndNavigationAcrossEveryScannedBatch() async throws {
        let (scanner, root) = try setup()
        let files = try (0..<212).map { try write(root, String(format: "Note %03d.txt", $0)) }
        // The enumeration order depends on the filesystem. Make the last entry contain the most blocks.
        let stream = try XCTUnwrap(WatchDirectory(root, expected: XCTUnwrap(directoryInfo(root)), moved: false))
        var last: String?
        while let name = try stream.nextName() { last = name }
        let big = root.appending(component: try XCTUnwrap(last), directoryHint: .notDirectory)
        try Data(repeating: 73, count: 262_144).write(to: big)
        let inventory = try scanner.explore(root)
        let start = try inventory.reviewFolder(root, limit: 70)
        var review = start
        var marks = ExplorerSelection()
        let original = try await start.page(query: all, category: .all, order: .largest, number: 0, using: scanner)
        XCTAssertEqual(original.count, 70)
        XCTAssertFalse(original.rows.contains { $0.id == big })
        XCTAssertTrue(try XCTUnwrap(original.rows.first).mark(in: &marks))
        while review.limited {
            review = try await review.continuing(using: scanner)
            let list = try await review.page(query: all, category: .all, order: .largest, number: 0, using: scanner)
            XCTAssertEqual(list.count, min(review.batch * 70, files.count))
            XCTAssertEqual(list.total, review.totalBytes)
            XCTAssertLessThanOrEqual(review.report.files.count, 70)
            XCTAssertLessThanOrEqual(list.rows.count, 100)
        }
        XCTAssertEqual(review.batch, 4)
        XCTAssertEqual(review.report.files.count, 2)
        let first = try await review.page(query: all, category: .all, order: .largest, number: 0, using: scanner)
        XCTAssertEqual(first.rows.first?.id, big)
        XCTAssertEqual(first.last, 2)
        XCTAssertTrue(try XCTUnwrap(first.rows.first).mark(in: &marks))
        let sorted = try files.sorted { $0.path < $1.path }.map { try XCTUnwrap(FileItem.capture($0)) }
        XCTAssertEqual(first.total, sorted.reduce(0) { $0 + $1.allocated })
        for requested in [2, 1, 0, 20] {
            let page = try await review.page(query: all, category: .documents, order: .name, number: requested, using: scanner)
            XCTAssertEqual(page.number, min(requested, 2))
            XCTAssertEqual(page.rows.map(\.id), sorted.dropFirst(page.number * 100).prefix(100).map(\.url))
        }
        let plan = try marks.plan(using: scanner)
        XCTAssertEqual(plan.files.count, 2)
        // An earlier review cannot acquire rows discovered later by a concurrent continuation.
        let unchanged = try await start.page(query: all, category: .all, order: .largest, number: 0, using: scanner)
        XCTAssertEqual(unchanged.rows.map(\.id), original.rows.map(\.id))
    }

    func testCumulativeFiltersAndProtectedCoverage() async throws {
        let (initial, root) = try setup()
        var scanner = initial
        let oldest = try write(root, "Beta/alpha.txt", age: 90)
        let image = try write(root, "Alpha/New.jpg", age: 3)
        let recent = try write(root, "Alpha/zulu.txt", age: 40)
        let literal = try write(root, "Alpha/100%_done.txt")
        let ignored = try write(root, "Skip.pdf")
        scanner.ignored.insert(ignored)
        for name in ["Zip.zip", ".hidden.txt", "Box.utm/Note.pdf", "Lab/.git/HEAD", "Lab/Note.txt",
                     "Managed/.harness-run.json", "Managed/File.jpg", ".codex/runs/test/Note.pdf",
                     "Virtual Machines/Disk.txt", "Test.vmwarevm/part.txt"] {
            try write(root, name)
        }
        let inventory = try scanner.explore(root)
        var review = try inventory.reviewFolder(root, limit: 3)
        while review.limited { review = try await review.continuing(using: scanner) }
        XCTAssertGreaterThan(review.batch, 2)
        XCTAssertEqual(review.eligible, 4)
        XCTAssertEqual(review.ignoredCount, 1)
        XCTAssertGreaterThanOrEqual(review.excludedCount, 8)
        let matched = try await review.page(query: all, category: .all, order: .oldest, number: 0, using: scanner)
        XCTAssertEqual(matched.rows.map(\.id), [oldest, literal, recent, image])
        let byName = try await review.page(query: all, category: .all, order: .name, number: 0, using: scanner)
        XCTAssertEqual(byName.rows.map(\.id), [literal, oldest, image, recent])
        let byPath = try await review.page(query: all, category: .all, order: .path, number: 0, using: scanner)
        XCTAssertEqual(byPath.rows.map(\.id), [literal, image, recent, oldest])
        var query = all
        query.filter.minimumDays = 30
        query.search = "  ALPHA  "
        let docs = try await review.page(query: query, category: .documents, order: .newest, number: 0, using: scanner)
        XCTAssertEqual(docs.rows.map(\.id), [recent, literal, oldest])
        XCTAssertEqual(docs.total, docs.rows.reduce(0) { $0 + ($1.file?.allocated ?? 0) })
        query.search = "%_"
        let only = try await review.page(query: query, category: .all, order: .name, number: 0, using: scanner)
        XCTAssertEqual(only.rows.map(\.id), [literal])
        query.filter.minimumBytes = 10_000_000
        let empty = try await review.page(query: query, category: .all, order: .largest, number: 2, using: scanner)
        XCTAssertEqual(empty.count, 0)
        XCTAssertEqual(empty.total, 0)
        XCTAssertEqual(empty.number, 0)
    }

    func testDraftRebuildsAllBatchesAndRestoresSortAnchorAndOnlyFreshMarks() async throws {
        let (scanner, root) = try setup()
        let files = try (0..<111).map { try write(root, String(format: "Item-%03d.txt", $0)) }
        var review = try scanner.explore(root).reviewFolder(root, limit: 45)
        while review.limited { review = try await review.continuing(using: scanner) }
        var query = all
        query.filter.minimumDays = 30
        query.search = "item-"
        var marks = ExplorerSelection()
        let first = try await review.page(query: query, category: .documents, order: .name, number: 0, using: scanner)
        let last = try await review.page(query: query, category: .documents, order: .name, number: 1, using: scanner)
        XCTAssertTrue(try XCTUnwrap(first.rows.first).mark(in: &marks))
        XCTAssertTrue(try XCTUnwrap(last.rows.first).mark(in: &marks))
        try await scanner.saveExplorerDraft(review, marks: marks, query: query, category: .documents, order: .name,
                                            page: 1, anchor: files[105])
        let loaded = try await scanner.explorerDraft()
        let saved = try XCTUnwrap(loaded)
        XCTAssertEqual(saved.page, 1)
        XCTAssertEqual(saved.order, .name)
        XCTAssertEqual(saved.anchor, files[105])
        XCTAssertEqual(saved.query, query)
        let path = scanner.home.appending(path: "Library/Application Support/DiskCove/ExplorerDraft.json")
        let text = try String(contentsOf: path, encoding: .utf8)
        XCTAssertFalse(text.contains("Item-042.txt"))
        // An in-place change leaves the directory identity alone. The old index is not trusted on resume.
        let handle = try FileHandle(forWritingTo: files[0])
        try handle.write(contentsOf: Data("edited".utf8))
        try handle.close()
        try FileManager.default.setAttributes([.modificationDate: Date.now], ofItemAtPath: files[0].path)
        let (resumed, checked, reset) = try saved.resume(using: scanner)
        XCTAssertFalse(reset)
        XCTAssertEqual(resumed.batch, 3)
        XCTAssertEqual(checked?.issues.map(\.id), [files[0]])
        XCTAssertEqual(checked?.current.urls, [files[100]])
        let page = try await resumed.page(query: saved.query, category: saved.category, order: saved.order, number: 0,
                                          anchor: saved.anchor, using: scanner)
        XCTAssertEqual(page.number, 1)
        XCTAssertEqual(page.count, 110)
        XCTAssertEqual(page.rows.map(\.id), Array(files.dropFirst(101)))
        let stale = try await review.page(query: query, category: .documents, order: .name, number: 0, using: scanner)
        let replaced = try XCTUnwrap(stale.rows.first)
        XCTAssertNil(replaced.file)
        var rejected = ExplorerSelection()
        XCTAssertFalse(replaced.mark(in: &rejected))
        XCTAssertThrowsError(try marks.plan(using: scanner))
        var changed = scanner
        changed.ignored.insert(files[100])
        do {
            _ = try await review.page(query: query, category: .all, order: .name, number: 0, using: changed)
            XCTFail("The stale scope was accepted")
        } catch SpaceInventory.Failure.changed {}
        let (fresh, subset, restarted) = try saved.resume(using: changed)
        XCTAssertTrue(restarted)
        XCTAssertEqual(fresh.batch, 1)
        XCTAssertEqual(subset?.current.count, 0)
        XCTAssertEqual(subset?.issues.count, 2)
    }

    func testCancellationAndRetryCannotPublishAnOverwrittenBranch() async throws {
        let (scanner, root) = try setup()
        for i in 0..<12 { try write(root, "Item \(i).txt") }
        let start = try scanner.explore(root).reviewFolder(root, limit: 4)
        let next = try await start.continuing(using: scanner)
        let retry = try await start.continuing(using: scanner)
        do {
            _ = try await next.page(query: all, category: .all, order: .largest, number: 0, using: scanner)
            XCTFail("A superseded batch should not lead to a different selection")
        } catch SpaceInventory.Failure.changed {}
        let query = all
        let stopped = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await retry.page(query: query, category: .all, order: .path, number: 0, using: scanner)
        }
        do { _ = try await stopped.value; XCTFail("Cancellation ignored") } catch is CancellationError {}
        let final = try await retry.continuing(using: scanner)
        let result = try await final.page(query: query, category: .all, order: .name, number: 0, using: scanner)
        XCTAssertEqual(result.count, 12)
        XCTAssertFalse(final.limited)
    }
}
