import Darwin
import Foundation
import XCTest
@testable import CoveCore

final class QuarantineTests: XCTestCase {
    private let fm = FileManager.default
    private let contents = Data("harmless scanner fixture".utf8)

    private func sample() throws -> (URL, FileItem, Quarantine) {
        let home = try fixture()
        for path in ["Downloads", "Library/Application Support"] {
            try fm.createDirectory(at: home.appending(path: path), withIntermediateDirectories: true)
        }
        let url = home.appending(path: "Downloads/Example.txt")
        try contents.write(to: url)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        return (home, try XCTUnwrap(FileItem.capture(url)), Quarantine(home: home, idle: { _ in true }))
    }

    private func payload(_ home: URL, _ entry: Quarantine.Entry) -> URL {
        home.appending(path: "Library/Application Support/DiskCove/Quarantine/" + entry.id.uuidString)
    }

    func testQuarantineAndRestoreAcrossLaunchesPreserveContentsWithoutExecution() throws {
        let (home, item, store) = try sample()
        XCTAssertTrue(try store.entries().isEmpty)
        XCTAssertTrue(store.canIsolate(item, ignoring: .init()))
        let entry = try store.isolate(item, threat: "Example.Test", ignoring: .init())
        let file = payload(home, entry)
        XCTAssertFalse(fm.fileExists(atPath: item.url.path))
        XCTAssertEqual(try XCTUnwrap(metadata(file)).st_mode & 0o777, 0o600)
        XCTAssertEqual(try XCTUnwrap(directoryInfo(file.deletingLastPathComponent())).st_mode & 0o777, 0o700)
        let reopened = Quarantine(home: home)
        let record = try XCTUnwrap(reopened.entries().first)
        XCTAssertNil(record.issue)
        XCTAssertEqual(record.threat, "Example.Test")
        XCTAssertEqual(record.original, item.url)
        XCTAssertEqual(record.id, entry.id)
        XCTAssertThrowsError(try reopened.restore(record, ignoring: IgnoreList(paths: [item.url.path])))
        try reopened.restore(record, ignoring: .init())
        XCTAssertEqual(try Data(contentsOf: item.url), contents)
        XCTAssertEqual(try XCTUnwrap(metadata(item.url)).st_mode & 0o777, 0o600)
        XCTAssertTrue(try store.entries().isEmpty)
        XCTAssertThrowsError(try store.restore(entry, ignoring: .init()))
    }

    func testExcludedBusyChangedAndLinkedFilesNeverMove() throws {
        let (home, item, store) = try sample()
        let busy = Quarantine(home: home, idle: { _ in false })
        XCTAssertThrowsError(try busy.isolate(item, threat: "Test", ignoring: .init()))
        XCTAssertThrowsError(try store.isolate(item, threat: "", ignoring: .init()))
        XCTAssertThrowsError(try store.isolate(item, threat: "Test", ignoring: IgnoreList(paths: [item.url.path])))
        for name in ["Downloads/.env", "Downloads/private.pem", "Downloads/test.part", "Downloads/App.app/subfile", "Elsewhere"] {
            let url = home.appending(path: name)
            try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try contents.write(to: url)
            let file = try XCTUnwrap(FileItem.capture(url))
            XCTAssertFalse(store.canIsolate(file, ignoring: .init()))
        }
        let link = home.appending(path: "Downloads/Link")
        try fm.linkItem(at: item.url, to: link)
        XCTAssertThrowsError(try store.isolate(item, threat: "Test", ignoring: .init()))
        try fm.removeItem(at: item.url)
        try fm.createSymbolicLink(at: item.url, withDestinationURL: link)
        XCTAssertThrowsError(try store.isolate(item, threat: "Test", ignoring: .init()))
        try fm.removeItem(at: item.url)
        try contents.write(to: item.url)
        XCTAssertThrowsError(try store.isolate(item, threat: "Test", ignoring: .init()))
        XCTAssertEqual(try Data(contentsOf: item.url), contents)
        XCTAssertTrue(try store.entries().isEmpty)
    }

    func testNoOverwriteAndChangedPayloadCannotBeRestored() throws {
        let (home, item, store) = try sample()
        let entry = try store.isolate(item, threat: "Test", ignoring: .init())
        let existing = Data("other file".utf8)
        try existing.write(to: item.url)
        XCTAssertThrowsError(try store.restore(entry, ignoring: .init()))
        XCTAssertEqual(try Data(contentsOf: item.url), existing)
        try fm.removeItem(at: item.url)
        try fm.createSymbolicLink(at: item.url, withDestinationURL: home.appending(path: "Missing"))
        XCTAssertThrowsError(try store.restore(entry, ignoring: .init()))
        try fm.removeItem(at: item.url)
        let file = payload(home, entry)
        try contents.write(to: file, options: .atomic)
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        XCTAssertNotNil(try store.entries().first?.issue)
        XCTAssertThrowsError(try store.restore(entry, ignoring: .init()))
        XCTAssertFalse(fm.fileExists(atPath: item.url.path))
        XCTAssertEqual(try Data(contentsOf: file), contents)
    }

    func testLinkedVaultAndReplacedDownloadsAreRejected() throws {
        let (home, item, store) = try sample()
        let vault = home.appending(path: "Library/Application Support/DiskCove/Quarantine")
        try fm.createDirectory(at: vault.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fm.createSymbolicLink(at: vault, withDestinationURL: home)
        XCTAssertThrowsError(try store.isolate(item, threat: "Test", ignoring: .init()))
        XCTAssertTrue(item.isCurrent())
        XCTAssertTrue(try store.entries().isEmpty)
        try fm.removeItem(at: vault)
        let entry = try store.isolate(item, threat: "Test", ignoring: .init())
        let folder = item.url.deletingLastPathComponent()
        try fm.moveItem(at: folder, to: home.appending(path: "Old"))
        try fm.createDirectory(at: folder, withIntermediateDirectories: false)
        XCTAssertThrowsError(try store.restore(entry, ignoring: .init()))
        XCTAssertEqual(try Data(contentsOf: payload(home, entry)), contents)
    }
}
