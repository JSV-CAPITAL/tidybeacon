import XCTest
import os
@testable import CoveCore

final class SpaceInventoryTests: XCTestCase {
    private let fm = FileManager.default

    @discardableResult
    private func write(_ root: URL, _ name: String, _ count: Int = 8192) throws -> FileItem {
        let url = root.appending(path: name, directoryHint: .notDirectory)
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(repeating: 42, count: count).write(to: url)
        return try XCTUnwrap(FileItem.capture(url))
    }

    func testPartialSpaceReadingsUseTheSameAccountingAsTheFinalMap() throws {
        let root = try fixture()
        let a = try write(root, "a.pdf")
        let b = try write(root, "Folder/b.mov")
        try fm.linkItem(at: a.url, to: root.appending(path: "copy.pdf"))
        _ = try write(root, "Ignored/media.jpg")
        let readings = OSAllocatedUnfairLock(initialState: [SpaceProgress]())
        var scanner = CoveCore.Scanner(home: root)
        scanner.ignored = IgnoreList(paths: [root.appending(path: "Ignored").path])
        scanner.onPreview = { if case .space(let value) = $0 { readings.withLock { $0.append(value) } } }
        let report = try scanner.explore(root)
        let samples = readings.withLock { $0 }
        XCTAssertEqual(samples.first?.files, 1)
        XCTAssertEqual(report.files, 2)
        XCTAssertEqual(report.measured, a.allocated + b.allocated)
        XCTAssertEqual(report.ignored, 1)
        for sample in samples {
            XCTAssertEqual(sample.categories.values.reduce(0, +), sample.measured)
            XCTAssertLessThanOrEqual(sample.measured, report.measured)
            XCTAssertLessThanOrEqual(sample.files, report.files)
        }
    }

    func testCancellationFromFirstSpacePreviewDiscardsTheMap() async throws {
        let root = try fixture()
        _ = try write(root, "Folder/item.txt")
        let job = Task {
            var scanner = CoveCore.Scanner(home: root)
            scanner.onPreview = { _ in withUnsafeCurrentTask { $0?.cancel() } }
            return try scanner.explore(root)
        }
        do { _ = try await job.value; XCTFail("Cancelled preview returned a map") }
        catch is CancellationError {}
    }

    func testReadOnlyCoverageBeyondHomeAndCleanupScopes() async throws {
        let disk = try fixture()
        let home = disk.appending(path: "Home")
        let scanner = CoveCore.Scanner(home: home)
        let categories: [SpaceCategory: FileItem] = [
            .applications: try write(disk, "Applications/Sample.app/Contents/Info.plist"),
            .developer: try write(home, "Library/Developer/Xcode/DerivedData/bin"),
            .documents: try write(home, "Documents/Guide.pdf"),
            .media: try write(home, "Pictures/img.jpg"),
            .models: try write(home, ".cache/huggingface/models/x.bin"),
            .caches: try write(home, "Library/Caches/test.dat"),
            .other: try write(disk, "Other/unknown")
        ]
        let result = try scanner.explore(disk)
        XCTAssertEqual(result.categories, categories.mapValues(\.allocated))
        XCTAssertEqual(result.files, categories.count)
        XCTAssertEqual(result.measured, categories.values.reduce(0) { $0 + $1.allocated })
        let root = await result.entries(in: disk, largest: false)
        XCTAssertEqual(root.count, 3)
        XCTAssertEqual(root.reduce(0) { $0 + $1.allocated }, result.measured)
        let children = await result.entries(in: home, largest: false)
        XCTAssertEqual(Set(children.map(\.id.lastPathComponent)), ["Library", ".cache", "Documents", "Pictures"])
        let focused = try scanner.explore(home.appending(path: "Library/Caches"))
        XCTAssertEqual(focused.categories, [.caches: focused.measured])
        let files = await result.entries(in: disk, largest: true)
        XCTAssertEqual(Set(files.filter(\.canPreview).map(\.id.lastPathComponent)), ["Guide.pdf", "img.jpg"])
        XCTAssertThrowsError(try scanner.scan(.files(disk)))
        XCTAssertFalse(scanner.permitsMove(from: home.appending(path: "Library"), scope: .space(disk)))
    }

    func testCloudCategoryIncludesLocalProviderFilesAcrossDriveAndFocusedScans() async throws {
        let home = try fixture()
        let folder = home.appending(path: "Library/CloudStorage/OneDrive-Personal/Caches")
        let document = try write(folder, "Report.pdf")
        let image = try write(home, "Library/Mobile Documents/com~apple~CloudDocs/Photo.jpg")
        let unrelated = try write(home, "Downloads/Dropbox/Guide.pdf")
        let scanner = CoveCore.Scanner(home: home)
        let report = try scanner.explore(home)
        XCTAssertEqual(report.categories, [.cloud: document.allocated + image.allocated, .documents: unrelated.allocated])
        let focused = try scanner.explore(folder)
        XCTAssertEqual(focused.categories, [.cloud: document.allocated])
        let files = await focused.entries(in: folder, largest: true)
        XCTAssertFalse(try XCTUnwrap(files.first).canPreview)
    }

    func testRejectsSymlinksAndChangedPreviewsAndCountsHardLinksOnce() async throws {
        let root = try fixture()
        let document = try write(root, "One/example.txt")
        let shared = try write(root, "shared.txt")
        try fm.linkItem(at: shared.url, to: root.appending(path: "copy.txt"))
        let link = root.appending(path: "alias")
        try fm.createSymbolicLink(at: link, withDestinationURL: document.url.deletingLastPathComponent())
        let ignored = try write(root, "Ignored/skip")
        var scanner = CoveCore.Scanner(home: root)
        scanner.ignored.insert(ignored.url.deletingLastPathComponent())
        XCTAssertThrowsError(try scanner.explore(link))
        XCTAssertThrowsError(try scanner.explore(ignored.url.deletingLastPathComponent()))
        let result = try scanner.explore(root)
        XCTAssertEqual(result.ignored, 1)
        XCTAssertEqual(result.files, 2)
        XCTAssertEqual(result.measured, document.allocated + shared.allocated)
        let files = await result.entries(in: root, largest: true)
        let entry = try XCTUnwrap(files.first(where: \.canPreview))
        XCTAssertEqual(entry.previewURL()?.path, document.url.path)
        try fm.moveItem(at: document.url, to: root.appending(path: "moved"))
        try write(root, "One/example.txt")
        XCTAssertNil(entry.previewURL())
    }

    func testDriveAndFolderKeepSeparateBaselinesAndRejectReplacedRoot() async throws {
        let home = try fixture()
        try fm.createDirectory(at: home.appending(path: "Library/Application Support"), withIntermediateDirectories: true)
        let drive = home.appending(path: "Mount", directoryHint: .isDirectory)
        try write(drive, ".cache/nested")
        let scanner = CoveCore.Scanner(home: home)
        func inventory() throws -> SpaceInventory {
            try SpaceInventory(drive, home: home, rules: .init(), volumeRoot: drive) { _, _ in }
        }
        let scan = try inventory()
        XCTAssertTrue(scan.wholeVolume)
        let volume = StorageComparison(inventory: scan)
        let initial = try await volume.review()
        guard scan.volumeID?.isEmpty == false else {
            XCTAssertFalse(initial.canSave)
            return
        }
        try await volume.save(initial)
        let folder = StorageComparison(inventory: try scanner.explore(drive))
        let separate = try await folder.review()
        XCTAssertFalse(separate.hasBaseline)
        try await folder.save(separate)
        let added = try write(drive, ".cache/more", 65536)
        let change = try await StorageComparison(inventory: inventory()).review()
        XCTAssertEqual(change.changes.map(\.id), [".cache"])
        XCTAssertEqual(change.netChange, added.allocated)
        try fm.moveItem(at: drive, to: home.appending(path: "Old"))
        try write(drive, "other")
        let stale = try await volume.review()
        XCTAssertFalse(stale.canSave)
        let changed = try await StorageComparison(inventory: inventory()).review()
        XCTAssertTrue(changed.hasBaseline)
        XCTAssertTrue(changed.changes.isEmpty)
        XCTAssertNotNil(changed.message)
    }

    func testSummarizedVolumeRetainsGrowthInputsCategoriesAndLargestFiles() async throws {
        let home = try fixture()
        let root = home.appending(path: "Mount", directoryHint: .isDirectory)
        try write(root, "Users/Shared/note.txt")
        let biggest = try write(root, "Stuff/Album/clip.mov", 131072)
        try write(root, "Users/Me/.ssh/private.txt", 262144)
        try write(root, "Developer/test.bin")
        let full = try SpaceInventory(root, home: home, rules: .init(), volumeRoot: root) { _, _ in }
        let small = try SpaceInventory(root, home: home, rules: .init(), volumeRoot: root, detailBudget: 0) { _, _ in }
        XCTAssertTrue(small.summarized)
        XCTAssertFalse(full.summarized)
        XCTAssertEqual(small.files, 3)
        XCTAssertEqual(small.protected, 1)
        XCTAssertEqual(small.categories, full.categories)
        XCTAssertEqual(small.measured, full.measured)
        let rows = await small.entries(in: root, largest: false)
        let complete = await full.entries(in: root, largest: false)
        XCTAssertEqual(Set(rows.map(\.id.lastPathComponent)), ["Users", "Stuff", "Developer"])
        XCTAssertEqual(rows.map(\.allocated), complete.map(\.allocated))
        let largest = await small.entries(in: root, largest: true)
        XCTAssertEqual(largest.count, 3)
        XCTAssertEqual(largest.first?.id.path, biggest.url.path)
    }

    func testCancellableBeforeTraversal() async throws {
        let root = try fixture()
        try write(root, "note.txt")
        let worker = Task.detached {
            try CoveCore.Scanner(home: root).explore(root) { _, _ in
                withUnsafeCurrentTask { $0?.cancel() }
            }
        }
        do { _ = try await worker.value; XCTFail("Cancelled inventory completed") }
        catch is CancellationError {}
    }

    func testFocusedScanCannotReenterExcludedPrivateFolders() throws {
        let home = try fixture()
        let scanner = CoveCore.Scanner(home: home)
        for name in [".ssh", ".gnupg", "Keychains"] {
            let file = try write(home, "\(name)/Keys/example")
            XCTAssertThrowsError(try scanner.explore(file.url.deletingLastPathComponent()))
        }
        XCTAssertEqual(try scanner.explore(home).protected, 3)
    }
}
