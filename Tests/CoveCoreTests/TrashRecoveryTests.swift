import Foundation
import Darwin
import XCTest
@testable import CoveCore

final class TrashRecoveryTests: XCTestCase {
    private let fm = FileManager.default
    private let contents = Data("original".utf8)

    private func receipt() throws -> TrashRecovery {
        let home = try fixture()
        let src = home.appending(path: "Downloads/Résumé.txt")
        let bin = home.appending(path: ".Trash", directoryHint: .isDirectory)
        let target = bin.appending(path: "Résumé 2.txt")
        try fm.createDirectory(at: src.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fm.createDirectory(at: bin, withIntermediateDirectories: false)
        try contents.write(to: src)
        return try XCTUnwrap(TrashRecovery.record(src, bin: bin) {
            try self.fm.moveItem(at: $0, to: target)
            return target
        })
    }

    func testRestoresRenamedFileOnce() throws {
        let item = try receipt()
        try item.restore()
        XCTAssertEqual(try Data(contentsOf: item.original), contents)
        XCTAssertFalse(fm.fileExists(atPath: item.trashed.path))
        XCTAssertThrowsError(try item.restore())
    }

    func testPostMoveVerificationRejectsSwappedDestinationWithoutTouchingReplacement() throws {
        let receipt = try self.receipt()
        let directory = receipt.original.deletingLastPathComponent()
        let parent = Darwin.open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
        XCTAssertGreaterThanOrEqual(parent, 0)
        defer { close(parent) }
        let before = try XCTUnwrap(metadata(receipt.trashed))
        let handle = try FileHandle(forReadingFrom: receipt.trashed)
        defer { try? handle.close() }
        try receipt.restore()
        XCTAssertTrue(receipt.restoredFileMatches(handle.fileDescriptor, destination: parent, before: before))
        let originalCopy = directory.appending(path: "Moved.txt")
        try fm.moveItem(at: receipt.original, to: originalCopy)
        try contents.write(to: receipt.original)
        XCTAssertFalse(receipt.restoredFileMatches(handle.fileDescriptor, destination: parent, before: before))
        XCTAssertEqual(try Data(contentsOf: originalCopy), contents)
        XCTAssertEqual(try Data(contentsOf: receipt.original), contents)
    }

    func testOccupiedDestinationAndChangedTrashFileArePreserved() throws {
        let item = try receipt()
        let edits = Data("edited".utf8)
        try edits.write(to: item.original)
        XCTAssertThrowsError(try item.restore())
        XCTAssertEqual(try Data(contentsOf: item.original), edits)
        XCTAssertEqual(try Data(contentsOf: item.trashed), contents)
        try fm.removeItem(at: item.original)
        try edits.write(to: item.trashed, options: .atomic)
        XCTAssertThrowsError(try item.restore())
        XCTAssertEqual(try Data(contentsOf: item.trashed), edits)
        XCTAssertFalse(fm.fileExists(atPath: item.original.path))
    }

    func testReplacedOrLinkedParentBlocksRestore() throws {
        let item = try receipt()
        let folder = item.original.deletingLastPathComponent()
        let other = folder.deletingLastPathComponent().appending(path: "Old")
        try fm.moveItem(at: folder, to: other)
        try fm.createDirectory(at: folder, withIntermediateDirectories: false)
        XCTAssertThrowsError(try item.restore())
        try fm.removeItem(at: folder)
        try fm.createSymbolicLink(at: folder, withDestinationURL: other)
        XCTAssertThrowsError(try item.restore())
        XCTAssertEqual(try Data(contentsOf: item.trashed), contents)
    }

    func testUnknownResultDoesNotInventRecoveryOrReportMoveFailure() throws {
        let home = try fixture()
        let source = home.appending(path: "file")
        let bin = home.appending(path: ".Trash")
        try contents.write(to: source)
        XCTAssertNil(try TrashRecovery.record(source, bin: bin) { _ in nil })
        XCTAssertNil(try TrashRecovery.record(source, bin: bin) { $0 })
        XCTAssertThrowsError(try TrashRecovery.record(source, bin: bin) { _ in throw CocoaError(.fileWriteNoPermission) })
    }
}
