import Foundation
import XCTest
@testable import CoveCore

final class StorageComparisonTests: XCTestCase {
    private let fm = FileManager.default

    private func folder() throws -> URL {
        let home = try fixture()
        try fm.createDirectory(at: home.appending(path: "Library/Application Support"), withIntermediateDirectories: true)
        let root = home.appending(path: "Projects", directoryHint: .isDirectory)
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        return root
    }

    private func file(_ root: URL) -> URL {
        root.deletingLastPathComponent().appending(path: "Library/Application Support/DiskCove/SpaceBaseline.json")
    }

    @discardableResult
    private func write(_ root: URL, _ name: String, count: Int = 8192) throws -> FileItem {
        let url = root.appending(path: name, directoryHint: .notDirectory)
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(repeating: 65, count: count).write(to: url)
        return try XCTUnwrap(FileItem.capture(url))
    }

    private func comparison(_ root: URL, rules: IgnoreList = IgnoreList()) throws -> StorageComparison {
        var scanner = CoveCore.Scanner(home: root.deletingLastPathComponent())
        scanner.ignored = rules
        return StorageComparison(report: try scanner.scan(.space(root)), ignored: rules)
    }

    private func explorer(_ root: URL, budget: Int = 1_000_000) throws -> StorageComparison {
        let inventory = try SpaceInventory(root, home: root.deletingLastPathComponent(),
                                           rules: .init(), detailBudget: budget) { _, _ in }
        return StorageComparison(inventory: inventory)
    }

    private func drop(from start: Date, to end: Date) throws -> StorageTimeline.Event {
        var timeline = StorageTimeline()
        timeline.reset(enabled: true)
        let volume = UUID()
        for (date, free) in [(start, Int64(500)), (end, 200)] {
            let reading = StorageTrend.Point(available: free, total: 1_000, date: date)
            timeline.observe(reading, volume: volume, threshold: 50, rapid: nil, now: date)
        }
        return try XCTUnwrap(timeline.events.first)
    }

    func testInvestigationChoosesLatestCompatibleEarlierBaselineAndNeverBackfills() async throws {
        let root = try folder()
        let home = root.deletingLastPathComponent()
        try write(root, "Before/a.pdf")
        let scanner = CoveCore.Scanner(home: home)
        let first = try scanner.explore(root)
        let baseline = StorageComparison(inventory: first)
        try await baseline.save(baseline.review())
        var excluded = scanner
        excluded.ignored.insert(root.appending(path: "Before"))
        let other = StorageComparison(inventory: try excluded.explore(root))
        try await other.save(other.review())
        let start = Date()
        let addition = try write(root, "New/b.pdf")
        let event = try drop(from: start, to: .now)
        let later = try scanner.explore(root)
        let latest = StorageComparison(inventory: later)
        try await latest.save(latest.review())
        let current = StorageComparison(inventory: try scanner.explore(root, investigating: event))
        let review = try await current.review()
        XCTAssertEqual(review.savedDate, first.date)
        XCTAssertEqual(review.netChange, addition.allocated)
        XCTAssertNotNil(review.incidentNote)
        let wrongDate = try await current.review(comparingTo: later.date)
        XCTAssertNotNil(wrongDate.message)
        XCTAssertTrue(wrongDate.changes.isEmpty)
        let past = try drop(from: start - 35, to: start - 20)
        let uncovered = try await StorageComparison(inventory: scanner.explore(root, investigating: past)).review()
        XCTAssertNotNil(uncovered.message)
        XCTAssertTrue(uncovered.changes.isEmpty)
        XCTAssertTrue(uncovered.canSave)
    }

    func testRecentInvestigationLeadsAreBoundedPrivateAndReadOnly() async throws {
        let root = try folder()
        let home = root.deletingLastPathComponent()
        let start = Date() - 5
        for index in 1...36 { try write(root, "Photos/\(index).jpg") }
        let largest = try write(root, "Photos/largest.jpg", count: 131_072)
        let protected = ["Ignored/test.txt", ".codex/runs/name/file.jpg", ".lima/vm/data.txt",
                         "CloudStorage/OneDrive/demo.pdf", "Repo/.git", "Repo/demo.pdf",
                         "Library/Keychains/info.txt", "private.pem", "Docker.raw", "disk.qcow2"]
        for path in protected { try write(root, path, count: 262_144) }
        try fm.createSymbolicLink(at: root.appending(path: "linked.jpg"), withDestinationURL: largest.url)
        let event = try drop(from: start, to: .now)
        var scanner = CoveCore.Scanner(home: home)
        scanner.ignored.insert(root.appending(path: "Ignored"))
        let inventory = try scanner.explore(root, investigating: event)
        XCTAssertEqual(inventory.recentCount, 37)
        XCTAssertEqual(inventory.recent.count, 32)
        XCTAssertEqual(inventory.recent.first?.id, largest.url)
        XCTAssertTrue(inventory.recent.allSatisfy { $0.created && $0.id.pathExtension == "jpg" })
        let entries = await inventory.entries(in: root, largest: true)
        var selection = ExplorerSelection()
        XCTAssertFalse(entries.contains { $0.canPreview || selection.select($0, in: inventory) })
        let focused = try scanner.explore(root.appending(path: ".codex/runs"), investigating: event)
        XCTAssertEqual(focused.recentCount, 0)
        let earlier = try drop(from: start - 15, to: start)
        XCTAssertTrue(try scanner.explore(root, investigating: earlier).recent.isEmpty)
        XCTAssertTrue(try scanner.explore(root).recent.isEmpty)
        XCTAssertFalse(fm.fileExists(atPath: file(root).path))
    }

    func testNestedFolderHistoryIsOptInAndNetChangeCountsEachFileOnce() async throws {
        let root = try folder()
        try write(root, "Media/Albums/Pictures/private.png")
        let initial = try explorer(root)
        try await initial.save(initial.review())
        let plain = try String(contentsOf: file(root), encoding: .utf8)
        XCTAssertFalse(plain.contains("Albums"))
        let detailed = try explorer(root, budget: 0)
        let before = try await detailed.review()
        XCTAssertFalse(before.hasNested)
        try await detailed.save(before, includingNested: true)
        let json = try String(contentsOf: file(root), encoding: .utf8)
        XCTAssertTrue(json.contains("Pictures"))
        XCTAssertFalse(json.contains("private.png"))
        XCTAssertFalse(json.contains(root.path))
        let added = try write(root, "Media/Albums/Pictures/new.png", count: 65536)
        let second = try explorer(root, budget: 0)
        let review = try await second.review()
        XCTAssertTrue(review.hasNested)
        XCTAssertEqual(review.dates.count, 2)
        XCTAssertEqual(review.netChange, added.allocated)
        XCTAssertEqual(review.changes.map(\.id), ["Media"])
        XCTAssertEqual(Set(review.nestedChanges.map(\.id)), ["Media/Albums", "Media/Albums/Pictures"])
        XCTAssertEqual(review.changedParents, ["Media", "Media/Albums"])
        for change in review.nestedChanges {
            XCTAssertTrue(change.current?.folder == true)
            XCTAssertEqual(change.delta, added.allocated)
        }
        let topOnly = try await second.review(comparingTo: before.savedDate)
        XCTAssertTrue(topOnly.nestedChanges.isEmpty)
        XCTAssertEqual(topOnly.netChange, review.netChange)
        try await second.forget(topOnly, onlySelected: true)
        let remaining = try await second.review()
        XCTAssertEqual(remaining.dates, [try XCTUnwrap(review.savedDate)])
        XCTAssertTrue(remaining.hasNested)
        do { try await second.forget(review); XCTFail("Stale history accepted") } catch {}
    }

    func testHistoryRetainsLegacyBaselineAndIsolatesLocationsAndDates() async throws {
        let root = try folder()
        try write(root, "Books/A.pdf")
        let legacy = try explorer(root)
        try await legacy.save(legacy.review())
        let path = file(root)
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: path)) as? [String: Any])
        object.removeValue(forKey: "location")
        try JSONSerialization.data(withJSONObject: object).write(to: path)
        let other = root.deletingLastPathComponent().appending(path: "Other", directoryHint: .isDirectory)
        try write(other, "Songs/A.mp3")
        let separate = try explorer(other)
        let empty = try await separate.review()
        XCTAssertFalse(empty.hasBaseline)
        try await separate.save(empty, includingNested: true)
        let added = try write(root, "Books/B.pdf")
        let migrated = try await explorer(root).review()
        XCTAssertEqual(migrated.netChange, added.allocated)
        for _ in 0..<StorageComparison.historyLimit {
            let next = try explorer(root)
            try await next.save(next.review())
        }
        let after = try explorer(root)
        let recent = try await after.review()
        XCTAssertEqual(recent.dates.count, StorageComparison.historyLimit)
        XCTAssertFalse(recent.dates.contains(try XCTUnwrap(migrated.savedDate)))
        try await after.forget(recent)
        let gone = try await after.review()
        XCTAssertFalse(gone.hasBaseline)
        let kept = try await separate.review()
        XCTAssertTrue(kept.hasNested)
        XCTAssertEqual(kept.savedName, "Other")
    }

    func testCappedRankingNeverTreatsAnOmittedFolderAsNewAndRejectsUnsafePaths() async throws {
        let root = try folder()
        try write(root, "A/B/first.txt")
        let initial = try explorer(root)
        try await initial.save(initial.review(), includingNested: true)
        let path = file(root)
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: path)) as? [String: Any])
        object["limited"] = true
        object["nested"] = [String: Int64]()
        try JSONSerialization.data(withJSONObject: object).write(to: path)
        let second = try explorer(root)
        let partial = try await second.review()
        XCTAssertTrue(partial.nestedLimited)
        XCTAssertTrue(partial.nestedChanges.isEmpty)
        for key in ["A/../escape", "/A/B", "A//C", "A/B/", "Z/Y", "A/B/C/D/E/F/G/H/I"] {
            object["nested"] = [key: 1]
            try JSONSerialization.data(withJSONObject: object).write(to: path)
            let damaged = try await second.review()
            XCTAssertTrue(damaged.damaged)
            XCTAssertFalse(damaged.canSave)
            XCTAssertTrue(damaged.nestedChanges.isEmpty)
        }
    }

    func testReviewTracksTopLevelGrowthAndLossAndForgets() async throws {
        let root = try folder()
        try write(root, "Photos/original.png")
        let old = try write(root, "old.txt")
        let first = try comparison(root)
        let initial = try await first.review()
        XCTAssertFalse(initial.hasBaseline)
        XCTAssertFalse(fm.fileExists(atPath: file(root).path))
        try await first.save(initial)
        let json = try String(contentsOf: file(root), encoding: .utf8)
        XCTAssertFalse(json.contains(root.path))
        XCTAssertFalse(json.contains("original.png"))
        XCTAssertEqual(try XCTUnwrap(metadata(file(root))).st_mode & 0o077, 0)

        try fm.removeItem(at: old.url)
        let added = try write(root, "Photos/extra.png", count: 65536)
        try write(root, ".hidden")
        let second = try comparison(root)
        let changed = try await second.review()
        XCTAssertNil(changed.message)
        XCTAssertEqual(changed.savedName, "Projects")
        XCTAssertEqual(changed.changes.map(\.id), ["Photos", "old.txt"])
        XCTAssertEqual(changed.changes.map(\.delta), [added.allocated, -old.allocated])
        XCTAssertEqual(changed.netChange, added.allocated - old.allocated)
        XCTAssertEqual(changed.changes.first?.current?.folder, true)
        XCTAssertNil(changed.changes.last?.current)
        try await second.save(changed)
        let replaced = try await second.review()
        XCTAssertTrue(replaced.changes.isEmpty)
        do { try await second.forget(changed); XCTFail("Stale review removed a newer baseline") } catch {}
        try await second.forget(replaced)
        XCTAssertFalse(fm.fileExists(atPath: file(root).path))
        XCTAssertTrue(added.isCurrent())
    }

    func testSkippedIgnoredChangedAndReplacedRootsStopComparison() async throws {
        let root = try folder()
        let item = try write(root, "note.txt")
        let original = try comparison(root)
        let initial = try await original.review()
        try await original.save(initial)
        let newRules = try await comparison(root, rules: IgnoreList(paths: [item.url.path])).review()
        XCTAssertTrue(newRules.canSave)
        XCTAssertNotNil(newRules.message)
        XCTAssertTrue(newRules.changes.isEmpty)
        let excluded = try await comparison(root, rules: IgnoreList(paths: [root.path])).review()
        XCTAssertFalse(excluded.canSave)
        var partial = try CoveCore.Scanner(home: root.deletingLastPathComponent()).scan(.space(root))
        partial.skip("Denied")
        let unavailable = try await StorageComparison(report: partial, ignored: .init()).review()
        XCTAssertFalse(unavailable.canSave)
        XCTAssertTrue(unavailable.changes.isEmpty)
        try fm.moveItem(at: root, to: root.deletingLastPathComponent().appending(path: "Previous"))
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        let stale = try await original.review()
        XCTAssertFalse(stale.canSave)
        let replacement = try comparison(root)
        let different = try await replacement.review()
        XCTAssertNotNil(different.message)
        XCTAssertTrue(different.changes.isEmpty)
        try await replacement.forget(different)
        XCTAssertFalse(fm.fileExists(atPath: file(root).path))
    }

    func testInvalidEntriesAndSymlinksCannotSupplyPaths() async throws {
        let root = try folder()
        let item = try write(root, "visible.txt")
        let scan = try comparison(root)
        let initial = try await scan.review()
        try await scan.save(initial)
        let location = file(root)
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: location)) as? [String: Any])
        for entries: [String: Int64] in [["../outside": 5], ["negative": -1], ["a": .max, "b": 1]] {
            object["entries"] = entries
            try JSONSerialization.data(withJSONObject: object).write(to: location)
            let damaged = try await scan.review()
            XCTAssertNil(damaged.savedName)
            XCTAssertTrue(damaged.hasBaseline)
            XCTAssertNotNil(damaged.message)
            XCTAssertTrue(damaged.changes.isEmpty)
        }
        let damaged = try await scan.review()
        try fm.removeItem(at: location)
        try fm.createSymbolicLink(at: location, withDestinationURL: item.url)
        do { _ = try await scan.review(); XCTFail("Read linked baseline") } catch {}
        do { try await scan.save(damaged); XCTFail("Overwrote linked baseline") } catch {}
        do { try await scan.forget(damaged); XCTFail("Removed linked baseline") } catch {}
        XCTAssertTrue(item.isCurrent())
    }
}
