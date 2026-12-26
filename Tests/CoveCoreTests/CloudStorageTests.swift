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

    func testDiscoversProvidersAndKeepsThirdPartyClientsReadOnly() throws {
        let home = try fixture()
        let root = home.appending(path: "Drive", directoryHint: .isDirectory)
        let providers = home.appending(path: "Library/CloudStorage", directoryHint: .isDirectory)
        let local = try write(root, "Shared.pdf")
        let remote = try write(root, "Online/Shared.pdf")
        let google = try write(providers, "GoogleDrive-me@example.com/My Drive/Shared.pdf")
        let dropbox = try write(providers, "Dropbox (Team)/Shared.pdf", count: 4096)
        let personal = try write(providers, "OneDrive-Personal/Notes.txt")
        let work = try write(providers, "OneDrive-Work/Old.txt")
        try fm.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -91 * 86_400)], ofItemAtPath: work.path)
        let ignored = try write(providers, "Dropbox/Excluded.txt")
        let unsupported = try write(providers, "DropboxBackup/Shared.pdf")
        let linked = providers.appending(path: "GoogleDrive-Link")
        try fm.createSymbolicLink(at: linked, withDestinationURL: root)
        let storage = CloudStorage(root: root, providers: providers, status: { url in
            XCTAssertTrue(url == local || url == remote, "Only iCloud can ask for a sync check")
            return url == local ? .downloaded : .cloudOnly
        }, evict: { url in XCTAssertEqual(url, local) })
        let report = try storage.scan(ignoring: IgnoreList(paths: [ignored.path]))
        XCTAssertNil(report.folder)
        XCTAssertEqual(Set(report.providers.keys), Set(CloudProvider.allCases))
        XCTAssertEqual(Set(report.files.map(\.url)), [local, remote, google, dropbox, personal, work])
        XCTAssertEqual(report.providers[.oneDrive]?.logical, 2 * 8192)
        XCTAssertEqual(report.providers[.iCloud]?.local, FileItem.capture(local)?.allocated)
        XCTAssertEqual(report.total.eligible, FileItem.capture(local)?.allocated)
        XCTAssertEqual(report.total.online, 1)
        XCTAssertEqual(report.total.protected, 4)
        XCTAssertEqual(report.total.local, report.files.reduce(0) { $0 + $1.allocated })
        XCTAssertEqual(report.total.logical, 5 * 8192 + 4096)
        XCTAssertEqual(report.possibleCopies, [local, google])
        XCTAssertEqual(report.files.filter { report.matches($0, filter: .old) }.map(\.url), [work])
        XCTAssertTrue(report.files.allSatisfy { !report.matches($0, filter: .large) })
        XCTAssertEqual(report.files.filter { report.matches($0, filter: .eligible) }.map(\.url), [local])
        XCTAssertEqual(storage.release(report.files).filter { $0.failure == nil }.map(\.file.url), [local])
        let focused = try storage.scan(google.deletingLastPathComponent())
        XCTAssertEqual(focused.files.map(\.url), [google])
        XCTAssertTrue(focused.possibleCopies.isEmpty)
        XCTAssertThrowsError(try storage.scan(unsupported.deletingLastPathComponent()))
        XCTAssertThrowsError(try storage.scan(linked))
    }

    func testDiscoveryWithoutICloudRespectsIgnoredAndPinnedFolders() throws {
        let home = try fixture()
        let providers = home.appending(path: "CloudStorage", directoryHint: .isDirectory)
        let file = try write(providers, "Dropbox/Report.txt")
        let pinned = try write(providers, "OneDrive/Pinned/Report.txt").deletingLastPathComponent()
        let storage = CloudStorage(root: home.appending(path: "Missing"), providers: providers, pinned: { $0 == pinned },
            status: { _ in XCTFail("No iCloud client here"); return .downloaded }, evict: { _ in XCTFail() })
        let report = try storage.scan()
        XCTAssertEqual(report.files.map(\.url), [file])
        XCTAssertTrue(report.possibleCopies.isEmpty)
        XCTAssertTrue(try storage.scan(ignoring: IgnoreList(paths: [providers.path])).files.isEmpty)
        XCTAssertThrowsError(try storage.scan(pinned))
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
