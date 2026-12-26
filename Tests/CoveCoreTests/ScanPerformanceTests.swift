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
        for kind in [Kind.caches, .logs] {
            try FileManager.default.createDirectory(at: home.appending(path: kind.path), withIntermediateDirectories: true)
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

        let start = ContinuousClock.now
        let space = try scanner.scan(.space(root))
        let middle = ContinuousClock.now
        let smart = try scanner.smartScan()
        let end = ContinuousClock.now
        let files = folders * 100
        XCTAssertEqual(space.files.count, files)
        XCTAssertEqual(space.skipped, 0)
        XCTAssertEqual(smart.cleanup.skipped, 0)
        XCTAssertEqual(smart.downloads?.files.count, files)
        XCTAssertEqual(smart.duplicates?.skipped, 0)
        let groups = try XCTUnwrap(smart.duplicates?.groups)
        XCTAssertEqual(groups.count, folders)
        XCTAssertTrue(groups.allSatisfy { $0.files.count == 2 })
        let picks = Set(smart.suggestions.flatMap(\.files).map(\.url))
        XCTAssertEqual(picks.count, folders)
        XCTAssertEqual(TrashPlan(smart: smart, selection: picks)?.keepers.count, folders)
        print("DiskCove benchmark files=\(files) space=\(middle - start) smart=\(end - middle) pairs=\(groups.count)")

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
                    print("DiskCove benchmark phase=\(phase) cancellation=\(stopped - requested)")
                }
            }
            try await task.value
        }
    }
}
