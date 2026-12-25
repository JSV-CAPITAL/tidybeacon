import Foundation
import XCTest
@testable import CoveCore

final class ToolItemTests: XCTestCase {
    func testNestedChangesInvalidateReviewAndExternalLinkIsNotFollowed() throws {
        let base = try fixture()
        let app = base.appending(path: "Sample.app", directoryHint: .isDirectory)
        let nested = app.appending(path: "Contents/Frameworks", directoryHint: .isDirectory)
        let fm = FileManager.default
        try fm.createDirectory(at: nested, withIntermediateDirectories: true)
        let hidden = nested.appending(path: ".state")
        let outside = base.appending(path: "outside")
        try Data("ok".utf8).write(to: hidden)
        try Data("first".utf8).write(to: outside)
        let alias = app.appending(path: "alias")
        try fm.createSymbolicLink(at: alias, withDestinationURL: outside)
        XCTAssertNil(try ToolItem.capture(alias, label: "alias"))
        XCTAssertNil(try ToolItem.allocatedSize(alias))
        let item = try XCTUnwrap(ToolItem.capture(app, label: "Sample"))
        XCTAssertEqual(try ToolItem.allocatedSize(app), item.bytes)
        try Data("second".utf8).write(to: outside)
        XCTAssertTrue(item.isCurrent())
        try Data("no".utf8).write(to: hidden, options: .atomic)
        XCTAssertFalse(item.isCurrent())
        try Data().write(to: nested.appending(path: ".git"))
        XCTAssertNil(try ToolItem.capture(app, label: "Sample"))
        XCTAssertNil(try ToolItem.allocatedSize(app))
    }
}
