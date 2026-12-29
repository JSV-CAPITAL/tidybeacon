import Foundation
import os
import XCTest
@testable import CoveCore

final class ScanPerformanceTests: XCTestCase {
    func testFolderAndSmartScanWithMidScanCancellation() async throws {
        let home = try fixture()
        let scanner = CoveCore.Scanner(home: home)
        let root = scanner.downloadsRoot
        let folders = ProcessInfo.processInfo.environment["DISKCOVE_BENCHMARK"] == "1" ? 100 : 6
        for path in [Kind.caches.path, Kind.logs.path, "Apps", "Shared", "Library/LaunchAgents"] {
            try FileManager.default.createDirectory(at: home.appending(path: path), withIntermediateDirectories: true)
        }
        for folder in 0..<folders {
            let dir = root.appending(path: "Project \(folder)", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            for index in 0..<100 {
                // One pair per folder crosses the 256 KiB comparison chunk boundary.
                let key = max(1, index)
                var data = Data(repeating: 65, count: key == 1 ? 270_000 : 256 * (key % 16))
                data.append(contentsOf: "\(folder)/\(key)".utf8)
                try data.write(to: dir.appending(path: "Report \(index).txt"))
            }
        }
        try Data("partial".utf8).write(to: root.appending(path: "transfer.crdownload"))
        let log = home.appending(path: "Library/Logs/old.log")
        try Data(repeating: 19, count: 4096).write(to: log)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1)], ofItemAtPath: log.path)

        let firstMap = OSAllocatedUnfairLock(initialState: ContinuousClock.Instant?.none)
        let firstCheck = OSAllocatedUnfairLock(initialState: ContinuousClock.Instant?.none)
        let reviews = OSAllocatedUnfairLock(initialState: [(ContinuousClock.Instant, SmartCleanup.Section)]())
        var explorer = scanner
        explorer.onPreview = { _ in firstMap.withLock { $0 = $0 ?? .now } }
        let start = ContinuousClock.now
        let space = try explorer.explore(root)
        let middle = ContinuousClock.now
        let quick = try await CareScanTests.scan(home, options: .quick)
        let selection = Set(quick.cleanup.recommending(upTo: nil, keeping: [:]).keys)
        let review = try XCTUnwrap(quick.cleanup.plan(selecting: selection))
        let ready = ContinuousClock.now
        XCTAssertEqual(selection, [log])
        XCTAssertEqual(review.count, 1)
        XCTAssertNil(quick.smart.files)
        let deepStart = ContinuousClock.now
        let care = try await CareScanTests.scan(home, preview: { event in
            if case .check = event { firstCheck.withLock { $0 = $0 ?? .now } }
            if case .review(let section) = event {
                reviews.withLock { $0.append((.now, section)) }
            }
        })
        let end = ContinuousClock.now
        let smart = care.smart
        let files = folders * 100
        // Explorer measures the partial file too. Smart Scan excludes it from review.
        XCTAssertEqual(space.files, files + 1)
        XCTAssertEqual(space.measured, space.categories.values.reduce(0, +))
        XCTAssertEqual(space.skipped, 0)
        XCTAssertEqual(smart.cleanup.skipped, 0)
        XCTAssertEqual(smart.downloads?.files.count, files)
        let coverage = try XCTUnwrap(smart.duplicates?.duplicateCoverage)
        XCTAssertEqual(smart.duplicates?.skipped, 0, "Inventory skips \(coverage.inventorySkips), \(coverage.details.joined(separator: ", "))")
        let groups = try XCTUnwrap(smart.duplicates?.groups)
        XCTAssertEqual(groups.count, folders)
        XCTAssertTrue(groups.allSatisfy { $0.files.count == 2 })
        XCTAssertEqual(care.cleanup.plan(selecting: selection)?.count, 1)
        let picks = Set(smart.suggestions.filter { $0.id == .copies }.flatMap(\.files).map(\.url))
        XCTAssertEqual(picks.count, folders)
        XCTAssertEqual(TrashPlan(smart: smart, selection: picks)?.keepers.count, folders)
        let map = try XCTUnwrap(firstMap.withLock { $0 })
        let check = try XCTUnwrap(firstCheck.withLock { $0 })
        let previews = reviews.withLock { $0 }
        let (early, logs) = try XCTUnwrap(previews.first)
        XCTAssertEqual(logs.id, .logs)
        XCTAssertTrue(previews.dropFirst().allSatisfy { $0.1.id == .copies })
        XCTAssertEqual(logs.items.map(\.url), [log])
        let copies = previews.dropFirst().flatMap { $0.1.items }
        XCTAssertEqual(copies.count, picks.count)
        XCTAssertEqual(Set(copies.map(\.url)), picks)
        XCTAssertTrue(copies.allSatisfy { $0.keeper != nil })
        XCTAssertLessThanOrEqual(early, check)
        print("TidyBeacon first reviewable Deep finding=\(early - deepStart) items=1 fixture=empty-app-inventory")
        print("TidyBeacon first previews map=\(map - start) check=\(check - deepStart)")
        print("TidyBeacon first actionable Quick review=\(ready - middle) items=\(review.count) fixture=empty-app-inventory")
        print("TidyBeacon benchmark files=\(files) space=\(middle - start) smart=\(end - deepStart) pairs=\(groups.count)")

        for phase in ["Reading Downloads", "Comparing file contents"] {
            let request = OSAllocatedUnfairLock(initialState: ContinuousClock.Instant?.none)
            let task = Task {
                do {
                    _ = try scanner.smartScan { stage, count in
                        XCTAssertFalse(Task.isCancelled, "Progress continued after cancellation")
                        guard stage == phase, count > 0 else { return }
                        XCTAssertLessThan(count, files)
                        request.withLock { $0 = .now }
                        withUnsafeCurrentTask { $0?.cancel() }
                    }
                    XCTFail("Cancelled scan returned results during \(phase)")
                } catch is CancellationError {
                    let stopped = ContinuousClock.now
                    let requested = try XCTUnwrap(request.withLock { $0 })
                    print("TidyBeacon benchmark phase=\(phase) cancellation=\(stopped - requested)")
                }
            }
            try await task.value
        }
    }
}
