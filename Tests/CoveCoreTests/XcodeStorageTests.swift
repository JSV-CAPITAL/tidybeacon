import Foundation
import XCTest
@testable import CoveCore

final class XcodeStorageTests: XCTestCase {
    private let fm = FileManager.default
    private let derived = "Library/Developer/Xcode/DerivedData"
    private let project = "Sample-abcdefghijklmnopqrstuvwxabcd"
    private let old = Date().addingTimeInterval(-8 * 86_400)

    private func setupProject(_ home: URL) throws -> URL {
        let dir = home.appending(path: "\(derived)/\(project)", directoryHint: .isDirectory)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data("fixture".utf8).write(to: dir.appending(path: "info.plist"))
        return dir
    }

    @discardableResult
    private func output(_ root: URL, _ path: String, recent: Bool = false) throws -> URL {
        let dir = root.appending(path: path, directoryHint: .isDirectory)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let file = dir.appending(path: "artifact")
        try Data("generated".utf8).write(to: file)
        if !recent { try fm.setAttributes([.modificationDate: old], ofItemAtPath: file.path) }
        try fm.setAttributes([.modificationDate: old], ofItemAtPath: dir.path)
        return dir
    }

    func testOffersOnlyKnownStaleOutputsAndCleansOnlyTheSelection() throws {
        let home = try fixture()
        let storage = XcodeStorage(home: home)
        XCTAssertTrue(try storage.scan().items.isEmpty)
        let dir = try setupProject(home)
        let parent = dir.deletingLastPathComponent()
        let products = try output(dir, "Build/Products")
        let index = try output(dir, "Index.noindex")
        let logs = try output(dir, "Logs")
        let modules = try output(parent, "ModuleCache.noindex")
        try output(dir, "Build/Intermediates.noindex", recent: true)
        try output(dir, "SourcePackages/checkouts")
        try output(dir, "Build/Source")
        try output(parent, "Unknown-target/Logs")
        try output(parent, "SourcePackages/Build/Products")
        try output(home, "Library/Developer/Xcode/Archives")

        let result = try storage.scan()
        XCTAssertEqual(Set(result.items.map(\.url)), Set([products, index, logs, modules]))
        let selected = try XCTUnwrap(result.items.first { $0.url == products })
        let moved = home.appending(path: "moved")
        let receipts = storage.clean([selected], isBusy: { false }) {
            try self.fm.moveItem(at: $0, to: moved)
            return moved
        }
        XCTAssertNil(try XCTUnwrap(receipts.first).failure)
        XCTAssertTrue(fm.fileExists(atPath: moved.appending(path: "artifact").path))
        XCTAssertTrue(fm.fileExists(atPath: index.path))
    }

    func testRefusesWrongLocationActiveBuildAndChangedContents() throws {
        let home = try fixture()
        let storage = XcodeStorage(home: home)
        let dir = try setupProject(home)
        let logs = try output(dir, "Logs")
        let other = try output(dir, "SourcePackages")
        let outside = try XCTUnwrap(ToolItem.capture(other, label: "Logs"))
        let selected = try XCTUnwrap(storage.scan().items.first)
        let busy = storage.clean([selected], isBusy: { true }) { _ in XCTFail("Active build"); return nil }
        XCTAssertNotNil(try XCTUnwrap(busy.first).failure)
        try Data("new".utf8).write(to: logs.appending(path: "artifact"))
        let results = storage.clean([selected, outside], isBusy: { false }) { _ in XCTFail("Ineligible target"); return nil }
        XCTAssertEqual(results.compactMap(\.failure).count, 2)
    }

    func testRejectsReplacedParentSymlinkAndRepository() throws {
        let home = try fixture()
        let storage = XcodeStorage(home: home)
        let dir = try setupProject(home)
        try output(dir, "Build/Products")
        try output(dir, "Index.noindex")
        let selected = try storage.scan().items
        XCTAssertEqual(selected.count, 2)
        let build = dir.appending(path: "Build")
        let relocated = home.appending(path: "relocated")
        try fm.moveItem(at: build, to: relocated)
        try fm.createSymbolicLink(at: build, withDestinationURL: relocated)
        try Data("repository".utf8).write(to: dir.appending(path: "Index.noindex/.git"))
        XCTAssertTrue(try storage.scan().items.isEmpty)
        let results = storage.clean(selected, isBusy: { false }) { _ in XCTFail("Unsafe tree"); return nil }
        XCTAssertEqual(results.compactMap(\.failure).count, 2)
    }
}
