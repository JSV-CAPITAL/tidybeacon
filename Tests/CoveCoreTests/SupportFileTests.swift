import Foundation
import XCTest
@testable import CoveCore

final class SupportFileTests: XCTestCase {
    private let fm = FileManager.default

    private func store() throws -> SupportFile {
        let home = try fixture()
        try fm.createDirectory(at: home.appending(path: "Library/Application Support"), withIntermediateDirectories: true)
        return SupportFile(home: home, filename: "Example.json")
    }

    func testStampsSurviveReopenAndRejectStaleChanges() throws {
        let file = try store()
        XCTAssertNil(try file.read().stamp)
        let initial = try file.write(Data(), replacing: nil)
        let empty = try file.read()
        XCTAssertEqual(empty.stamp, initial)
        XCTAssertNil(empty.data)
        let data = Data("saved".utf8)
        let latest = try file.write(data, replacing: initial)
        XCTAssertThrowsError(try file.write(Data(), replacing: initial))
        XCTAssertThrowsError(try file.forget(initial))
        let saved = try file.read()
        XCTAssertEqual(saved.data, data)
        XCTAssertEqual(saved.stamp, latest)
        try file.forget(latest)
        XCTAssertNil(try file.read().stamp)
    }

    func testRejectsPathComponentsAndLinkedStorage() throws {
        let file = try store()
        for name in ["", ".", "..", "../outside", "path/file", "alias\0suffix"] {
            XCTAssertThrowsError(try SupportFile(home: file.home, filename: name).write(Data(), replacing: nil))
        }
        let folder = file.home.appending(path: "Library/Application Support/DiskCove")
        try fm.createSymbolicLink(at: folder, withDestinationURL: file.home)
        XCTAssertThrowsError(try file.read())
        XCTAssertThrowsError(try file.write(Data(), replacing: nil))
        XCTAssertFalse(fm.fileExists(atPath: file.home.appending(path: file.filename).path))
    }
}
