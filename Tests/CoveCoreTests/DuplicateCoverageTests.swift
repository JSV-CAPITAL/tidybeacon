import Foundation
import XCTest
@testable import CoveCore

final class DuplicateCoverageTests: XCTestCase {
    private func folder(_ home: URL, _ name: String) throws -> URL {
        let root = home.appending(path: name, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    private func file(_ root: URL, _ name: String, size: Int = 4096) throws -> URL {
        let url = root.appending(path: name)
        try Data(repeating: 3, count: size).write(to: url)
        return url
    }

    func testReasonsSurviveComparisonWithoutLeakingPathsIntoSummaryOrUnifiedPlan() throws {
        let home = try fixture()
        let root = try folder(home, "Downloads")
        let missing = try file(root, "old.dmg")
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 100)], ofItemAtPath: missing.path)
        let changed = try file(root, "file")
        _ = try file(root, "same")
        let scanner = CoveCore.Scanner(home: home)
        let result = try scanner.smartScan { phase, count in
            guard phase == "Comparing file contents", count == 0 else { return }
            do {
                try FileManager.default.removeItem(at: missing)
                try Data(repeating: 2, count: 4096).write(to: changed, options: .atomic)
            } catch { XCTFail(error.localizedDescription) }
        }
        let report = try XCTUnwrap(result.duplicates)
        let info = try XCTUnwrap(report.duplicateCoverage)
        XCTAssertEqual(info.counts, [.changed: 1, .missing: 1])
        XCTAssertEqual(info.inventorySkips, 0)
        XCTAssertEqual(info.examples[.missing], missing)
        XCTAssertEqual(report.skipped, 2)
        XCTAssertFalse(info.details.joined().contains(missing.path))
        XCTAssertTrue(report.excluding(IgnoreList(paths: [missing.path])).duplicateCoverage!.examples.isEmpty)
        let plan = try SmartCleanup(smart: result, browsers: [], mail: [])
        XCTAssertFalse(plan.sections.flatMap(\.items).contains { $0.url == missing })
        let retry = try scanner.retryComparisons(report)
        XCTAssertNil(retry.duplicateCoverage?.rechecked)
        XCTAssertTrue(retry.groups.isEmpty)
        XCTAssertEqual(retry.skipped, 0)
    }

    func testDeniedFileIsExplainedAndRestoredAccessIsRechecked() throws {
        try XCTSkipIf(getuid() == 0, "Root can read files with no access bits")
        let home = try fixture()
        let root = try folder(home, "Downloads")
        let locked = try file(root, "unreadable")
        _ = try file(root, "first")
        XCTAssertEqual(chmod(locked.path, 0), 0)
        defer { _ = chmod(locked.path, 0o600) }
        let scanner = CoveCore.Scanner(home: home)
        let prior = try scanner.scan(.duplicates(root))
        XCTAssertEqual(prior.duplicateCoverage?.counts, [.denied: 1])
        XCTAssertTrue(prior.groups.isEmpty)
        XCTAssertEqual(chmod(locked.path, 0o600), 0)
        let retried = try scanner.retryComparisons(prior)
        XCTAssertEqual(retried.skipped, 0)
        XCTAssertEqual(retried.groups.count, 1)
    }

    func testProtectedMetadataAndCrossFolderRetryRecheckPeersAndOriginalKeeper() throws {
        let home = try fixture()
        let first = try folder(home, "Downloads")
        let second = try folder(home, "Documents")
        let root = try file(first, "keep")
        let extra = try file(second, "extra")
        let fork = try file(second, "protected", size: 5000)
        let other = try file(first, "other", size: 5000)
        _ = try file(second, "unrelated", size: 7000)
        let data = Data(repeating: 1, count: 1_048_577)
        try data.withUnsafeBytes {
            guard setxattr(fork.path, "com.apple.ResourceFork", $0.baseAddress, $0.count, 0, XATTR_NOFOLLOW) == 0
            else { throw CocoaError(.fileWriteUnknown) }
        }
        let scanner = CoveCore.Scanner(home: home)
        let smart = try scanner.smartScan(fileFolders: [first, second])
        let prior = try XCTUnwrap(smart.duplicates)
        XCTAssertEqual(prior.duplicateCoverage?.counts, [.metadata: 1])
        XCTAssertNil(TrashPlan(report: prior, selection: [other]))
        let pick = [extra: try XCTUnwrap(FileItem.capture(extra)).allocated]
        let updated = try scanner.retryComparisons(prior)
        XCTAssertEqual(updated.duplicateCoverage?.rechecked, 4)
        XCTAssertEqual(updated.duplicateCoverage?.counts, [.metadata: 1])
        XCTAssertEqual(updated.retainedDuplicatePicks(pick, from: prior), pick)
        XCTAssertNil(TrashPlan(report: updated, selection: [fork]))
        try Data(repeating: 3, count: 4096).write(to: root, options: .atomic)
        let replaced = try scanner.retryComparisons(updated)
        XCTAssertNil(replaced.duplicateCoverage?.rechecked)
        XCTAssertTrue(replaced.retainedDuplicatePicks(pick, from: updated).isEmpty)
        let original = try XCTUnwrap(TrashPlan(report: updated, selection: [extra]))
        XCTAssertNotNil(original.execute { _ in XCTFail("Stale keeper moved a file") }.first?.failure)
        XCTAssertNotNil(FileItem.capture(extra))
    }

    func testAllSameSizePeersAreRetriedAndChangedInventoryForcesFullComparison() async throws {
        let home = try fixture()
        let root = try folder(home, "Downloads")
        let item = try file(root, "a", size: 4_194_304)
        let copy = try file(root, "b", size: 4_194_304)
        let third = try file(root, "c", size: 4_194_304)
        try Data(repeating: 5, count: 4_194_304).write(to: third)
        _ = try file(root, "unique", size: 100)
        let scanner = CoveCore.Scanner(home: home)
        let inventory = try scanner.scan(.files(root))
        var report = try scanner.scan(.duplicates(root))
        // Inject the outcome of a transient short read without changing any stamps.
        report.groups = []
        report.duplicateCoverage?.inventory = inventory.files
        report.duplicateCoverage?.record(try XCTUnwrap(FileItem.capture(item)), .read)
        report.skipped = 1
        let partial = report
        let check = try scanner.retryComparisons(partial)
        XCTAssertEqual(check.duplicateCoverage?.rechecked, 3)
        XCTAssertEqual(check.skipped, 0)
        XCTAssertEqual(Set(check.groups.flatMap(\.files).map(\.url)), [item, copy])
        try await Task {
            do {
                _ = try scanner.retryComparisons(partial) { phase, _ in
                    if phase == "Rechecking copies and keepers" { withUnsafeCurrentTask { $0?.cancel() } }
                }
                XCTFail("Cancelled retry returned a review")
            } catch is CancellationError {}
        }.value
        let another = try file(root, "d", size: 4_194_304)
        let fallback = try scanner.retryComparisons(partial)
        XCTAssertNil(fallback.duplicateCoverage?.rechecked)
        XCTAssertEqual(Set(fallback.groups.flatMap(\.files).map(\.url)), [item, copy, another])
    }

    func testFolderGapsRemainSeparateAndAllRequestedLocationsAreRetried() throws {
        let home = try fixture()
        let first = try folder(home, "Downloads")
        let second = home.appending(path: "Documents", directoryHint: .isDirectory)
        _ = try file(first, "a")
        let scanner = CoveCore.Scanner(home: home)
        let initial = try XCTUnwrap(scanner.smartScan(fileFolders: [first, second]).duplicates)
        XCTAssertEqual(initial.duplicateCoverage?.inventorySkips, 1)
        XCTAssertTrue(initial.duplicateCoverage!.counts.isEmpty)
        _ = try file(folder(home, "Documents"), "b")
        let result = try scanner.retryComparisons(initial)
        XCTAssertEqual(result.groups.count, 1)
        XCTAssertEqual(result.skipped, 0)
    }
}
