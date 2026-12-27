import Darwin
import Foundation
import XCTest
@testable import CoveCore

final class TrashInventoryTests: XCTestCase {
    private let fm = FileManager.default

    @discardableResult
    private func write(_ base: URL, _ path: String, size: Int = 8192) throws -> URL {
        let url = base.appending(path: path, directoryHint: .notDirectory)
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(repeating: 42, count: size).write(to: url)
        return url
    }

    func testCountsOnlyThisUsersBinsAndRanksFoldersByAllocatedBytes() throws {
        let home = try fixture()
        let external = home.appending(path: "External", directoryHint: .isDirectory)
        let small = try write(home, ".Trash/small")
        let large = try write(home, ".Trash/Old project/.hidden", size: 262_144)
        let externalFile = try write(external, ".Trashes/\(getuid())/Report.txt")
        try write(external, ".Trashes/\(getuid() + 1)/Other")
        try write(home, ".Trash/.DS_Store")
        let bins = try TrashInventory(home: home, mounts: [external]).scan().bins
        XCTAssertEqual(bins.count, 2)
        let local = try XCTUnwrap(bins.first)
        XCTAssertEqual(local.items.map(\.id), [large.deletingLastPathComponent(), small])
        XCTAssertEqual(local.items.map(\.folder), [true, false])
        XCTAssertEqual(local.bytes, try XCTUnwrap(FileItem.capture(large)).allocated + XCTUnwrap(FileItem.capture(small)).allocated)
        XCTAssertEqual(bins.last?.items.map(\.id), [externalFile])
        XCTAssertTrue(fm.fileExists(atPath: large.path))
    }

    func testSingleDriveNeverFallsBackToOtherBinsOrAcceptsRemount() throws {
        let home = try fixture()
        let drive = home.appending(path: "Drive", directoryHint: .isDirectory)
        let other = home.appending(path: "Other", directoryHint: .isDirectory)
        let file = try write(drive, ".Trashes/\(getuid())/selected")
        try write(other, ".Trashes/\(getuid())/other")
        try write(home, ".Trash/home")
        let inventory = TrashInventory(home: home, mounts: [drive, other])
        let report = try inventory.scanVolume(at: drive) { true }
        XCTAssertEqual(report.bins.flatMap(\.items).map(\.id), [file])
        XCTAssertThrowsError(try inventory.scanVolume(at: home) { true })
        var calls = 0
        XCTAssertThrowsError(try inventory.scanVolume(at: drive) { calls += 1; return calls == 1 })
        XCTAssertEqual(calls, 2)
    }

    func testIgnoresProtectedTreesAndNeverFollowsLinks() throws {
        let home = try fixture()
        let hidden = try write(home, ".Trash/Hold/Keep.txt")
        let source = try write(home, "Outside/user-file")
        let linkedVolume = home.appending(path: "Drive", directoryHint: .isDirectory)
        try fm.createDirectory(at: linkedVolume, withIntermediateDirectories: true)
        try fm.createSymbolicLink(at: linkedVolume.appending(path: ".Trashes"), withDestinationURL: home)
        try write(home, "\(getuid())/Never")
        try fm.createSymbolicLink(at: home.appending(path: ".Trash/Link"), withDestinationURL: source.deletingLastPathComponent())
        try fm.linkItem(at: source, to: home.appending(path: ".Trash/Hardlink"))
        let inventory = TrashInventory(home: home, mounts: [linkedVolume])
        let report = try inventory.scan(ignoring: IgnoreList(paths: [hidden.path]))
        XCTAssertTrue(report.bins.flatMap(\.items).isEmpty)
        XCTAssertEqual(report.bins.first?.skipped, 3)
        XCTAssertEqual(report.bins.last?.unavailable, true)
        XCTAssertEqual(try inventory.scan().bins.flatMap(\.items).map(\.id), [hidden.deletingLastPathComponent()])
    }

    func testMissingAndInvalidBinsHaveDifferentStatesAndScanCanCancel() async throws {
        let home = try fixture()
        let scanner = TrashInventory(home: home, mounts: [])
        let bin = try XCTUnwrap(scanner.scan().bins.first)
        XCTAssertFalse(bin.unavailable)
        XCTAssertTrue(bin.items.isEmpty)
        try write(home, ".Trash")
        XCTAssertEqual(try scanner.scan().bins.first?.unavailable, true)
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try scanner.scan()
        }
        do { _ = try await task.value; XCTFail("Cancelled scan returned a report") }
        catch is CancellationError {}
    }
}
