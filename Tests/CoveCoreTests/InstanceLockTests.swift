import Foundation
import XCTest
@testable import CoveCore

final class InstanceLockTests: XCTestCase {
    func testOnlyOneHolderAndExistingFileCanBeReused() throws {
        let url = try fixture().appending(path: "launch.lock")
        do {
            let first = try XCTUnwrap(InstanceLock(at: url))
            let duplicate = try withExtendedLifetime(first) { try InstanceLock(at: url) }
            XCTAssertNil(duplicate)
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
        XCTAssertNotNil(try InstanceLock(at: url))
    }

    func testRefusesSymbolicAndHardLinksWithoutTouchingTheirTarget() throws {
        let root = try fixture()
        let file = root.appending(path: "unrelated")
        let link = root.appending(path: "launch.lock")
        let data = Data("keep".utf8)
        try data.write(to: file)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: file)
        XCTAssertThrowsError(try InstanceLock(at: link))
        try FileManager.default.removeItem(at: link)
        try FileManager.default.linkItem(at: file, to: link)
        XCTAssertThrowsError(try InstanceLock(at: link))
        XCTAssertEqual(try Data(contentsOf: file), data)
    }
}
