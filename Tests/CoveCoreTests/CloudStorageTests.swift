import Foundation
import XCTest
@testable import CoveCore

final class CloudStorageTests: XCTestCase {
    private let fm = FileManager.default

    @discardableResult
    private func write(_ root: URL, _ path: String, count: Int = 8192) throws -> URL {
        let url = root.appending(path: path, directoryHint: .notDirectory)
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(repeating: 42, count: count).write(to: url, options: .atomic)
        return url
    }

    func testSelectionOnlyReleasesVerifiedDownloadsAndReportsProviderErrors() throws {
        let root = try fixture()
        let local = try write(root, "Videos/Film.mov")
        let keep = try write(root, "Keep.txt")
        let remote = try write(root, "Cloud.txt", count: 123)
        let busy = try write(root, "Busy.txt")
        let unknown = try write(root, "Unknown.txt")
        let monitor = CloudStorage(root: root, status: { url in
            if url == remote { return .cloudOnly }
            if url == unknown { throw CocoaError(.fileReadUnknown) }
            return .downloaded
        }, evict: { url in
            if url == busy { throw CocoaError(.fileWriteNoPermission) }
            XCTAssertEqual(url, local)
        })
        let report = try monitor.scan(root)
        XCTAssertEqual(report.folder, root)
        XCTAssertEqual(report.files.count, 5)
        let rules = IgnoreList(paths: [local.deletingLastPathComponent().path, keep.path])
        XCTAssertEqual(Set(try monitor.scan(root, ignoring: rules).files.map(\.url)), [remote, busy, unknown])
        XCTAssertEqual(Set(report.files.filter(\.canRelease).map(\.url)), [local, keep, busy])
        let cloudOnly = try XCTUnwrap(report.files.first { $0.url == remote })
        XCTAssertEqual(cloudOnly.status, .cloudOnly)
        XCTAssertEqual(cloudOnly.size, 123)
        XCTAssertEqual(cloudOnly.allocated, 0)
        XCTAssertEqual(report.files.first { $0.url == unknown }?.status, .uncertain)
        let results = monitor.release(report.files.filter { $0.url != keep })
        XCTAssertEqual(results.count, 4)
        XCTAssertEqual(results.filter { $0.failure == nil }.map(\.file.url), [local])
        XCTAssertTrue(report.files.allSatisfy { fm.fileExists(atPath: $0.url.path) })
    }

    func testRestrictsRootsSkipsLinksPackagesRepositoriesAndProtectedItems() throws {
        let base = try fixture()
        let root = base.appending(path: "Drive", directoryHint: .isDirectory)
        let good = try write(root, "Personal/File.txt")
        let outside = try write(base, "Drive-other/External.txt")
        try write(root, "Library/support.dat")
        try write(root, "Photos.photoslibrary/Database")
        try write(root, "App.app/Contents/Fake")
        try write(root, "Project/.git/info")
        try write(root, "Project/Nested/Source.swift")
        try write(root, ".hidden")
        try write(root, "Empty.txt", count: 0)
        try fm.linkItem(at: outside, to: root.appending(path: "HardLink"))
        try fm.createSymbolicLink(at: root.appending(path: "Link"), withDestinationURL: outside)
        try fm.createSymbolicLink(at: root.appending(path: "FolderLink"), withDestinationURL: outside.deletingLastPathComponent())
        let storage = CloudStorage(root: root, status: { url in
            XCTAssertEqual(url, good)
            return .downloaded
        }, evict: { _ in XCTFail("Scanning must be read only") })
        for folder in [base, outside.deletingLastPathComponent(), root.appending(path: "FolderLink"),
                       root.appending(path: "Project/Nested"), root.appending(path: "App.app/Contents")] {
            XCTAssertThrowsError(try storage.scan(folder))
        }
        let report = try storage.scan(root)
        XCTAssertGreaterThan(report.skipped, 0)
        XCTAssertEqual(report.files.map(\.url), [good])
    }

    func testRechecksPinsFileIdentityAndSyncBeforeEachRelease() throws {
        let root = try fixture()
        let file = try write(root, "Personal/Letter.txt")
        let pinned = try write(root, "Offline.txt")
        let folder = file.deletingLastPathComponent()
        let noEviction: @Sendable (URL) throws -> Void = { _ in XCTFail("Unexpected eviction") }
        let storage = CloudStorage(root: root, pinned: { $0 == pinned }, status: { _ in .downloaded }, evict: noEviction)
        let report = try storage.scan(root)
        XCTAssertFalse(try XCTUnwrap(report.files.first { $0.url == pinned }).canRelease)
        let approved = try XCTUnwrap(report.files.first { $0.url == file })
        XCTAssertTrue(approved.canRelease)
        let folderPin = CloudStorage(root: root, pinned: { $0 == folder }, status: { _ in .downloaded }, evict: noEviction)
        XCTAssertNotNil(folderPin.release([approved]).first?.failure)
        XCTAssertThrowsError(try folderPin.scan(folder))
        let lostSync = CloudStorage(root: root, status: { _ in .uncertain }, evict: noEviction)
        XCTAssertNotNil(lostSync.release([approved]).first?.failure)
        try write(folder, "Letter.txt")
        XCTAssertNotNil(storage.release([approved]).first?.failure)
        let current = try XCTUnwrap(storage.scan(folder).files.first)
        let changedDuringLookup = CloudStorage(root: root, status: { _ in
            try Data().write(to: folder.appending(path: ".git"))
            return .downloaded
        }, evict: noEviction)
        XCTAssertNotNil(changedDuringLookup.release([current]).first?.failure)
    }

    func testRealMetadataOnLocalFileNeverQualifies() throws {
        let root = try fixture()
        try write(root, "Local.txt")
        let storage = CloudStorage(root: root, status: CloudStorage.syncStatus, evict: { _ in XCTFail() })
        let file = try XCTUnwrap(storage.scan(root).files.first)
        XCTAssertEqual(file.status, .uncertain)
        XCTAssertNotNil(storage.release([file]).first?.failure)
    }

    func testCancellationStopsScanAndRelease() async throws {
        let root = try fixture()
        try write(root, "File.txt")
        let storage = CloudStorage(root: root, status: { _ in .downloaded }, evict: { _ in XCTFail() })
        let files = try storage.scan(root).files
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            XCTAssertNotNil(storage.release(files).first?.failure)
            XCTAssertThrowsError(try storage.scan(root)) { XCTAssertTrue($0 is CancellationError) }
        }
        try await task.value
    }
}
