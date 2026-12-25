import Foundation
import XCTest
@testable import CoveCore

final class MailDownloadsTests: XCTestCase {
    private let fm = FileManager.default
    private let path = "Library/Containers/com.apple.mail/Data/Library/Mail Downloads"

    private func aged(_ home: URL) -> MailDownloads {
        MailDownloads(home: home, now: { Date(timeIntervalSinceNow: 32 * 86_400) })
    }

    @discardableResult
    private func write(_ root: URL, _ name: String) throws -> URL {
        let url = root.appending(path: name, directoryHint: .notDirectory)
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(repeating: 42, count: 8192).write(to: url)
        return url
    }

    func testOnlyReviewedOldCopyCanMoveAndMailboxesStayUntouched() throws {
        let home = try fixture()
        let service = aged(home)
        let empty = try service.scan { _ in false }
        XCTAssertFalse(empty.unavailable)
        XCTAssertTrue(empty.items.isEmpty)
        let copy = try write(home, "\(path)/\(UUID())/invoice.PDF")
        let other = try write(home, "\(path)/\(UUID())/receipt.pdf")
        let mailbox = try write(home, "Library/Mail/V10/Attachments/\(UUID())/invoice.PDF")
        try fm.setAttributes([.modificationDate: Date(timeIntervalSince1970: 10)], ofItemAtPath: copy.path)
        XCTAssertTrue(try MailDownloads(home: home).scan { _ in false }.items.isEmpty)
        XCTAssertEqual(try service.scan { _ in false }.items.count, 2)
        let report = try service.scan(ignoring: IgnoreList(paths: [other.path])) { _ in false }
        XCTAssertEqual(report.items.map(\.url), [copy])
        let foreign = try XCTUnwrap(ToolItem.capture(mailbox, label: mailbox.lastPathComponent))
        let bin = home.appending(path: ".Trash", directoryHint: .isDirectory)
        try fm.createDirectory(at: bin, withIntermediateDirectories: false)
        let moved = bin.appending(path: "moved.pdf")
        let receipts = service.clean(report.items + [foreign], isRunning: { _ in false }) { url in
            XCTAssertEqual(url, copy)
            return try TrashRecovery.record(url, bin: bin) {
                try self.fm.moveItem(at: $0, to: moved)
                return moved
            }
        }
        XCTAssertNil(receipts[0].failure)
        XCTAssertNotNil(receipts[1].failure)
        for file in [mailbox, other, moved, copy.deletingLastPathComponent()] {
            XCTAssertTrue(fm.fileExists(atPath: file.path))
        }
        try XCTUnwrap(receipts[0].recovery).restore()
        XCTAssertTrue(fm.fileExists(atPath: copy.path))
    }

    func testRejectsMixedFoldersMessagesLinksAndReplacedRoot() throws {
        let home = try fixture()
        let root = home.appending(path: path, directoryHint: .isDirectory)
        let target = try write(home, "private.pdf")
        let mixed = UUID()
        for name in ["direct.pdf", "Custom/report.pdf", "\(UUID())/1.emlx", "\(UUID())/file.pdf.part",
                     "\(mixed)/copy.pdf", "\(mixed)/.note", "\(UUID())/nested/other.pdf"] {
            try write(root, name)
        }
        let links = root.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try fm.createDirectory(at: links, withIntermediateDirectories: false)
        try fm.createSymbolicLink(at: links.appending(path: "link.pdf"), withDestinationURL: target)
        try fm.createSymbolicLink(at: root.appending(path: UUID().uuidString), withDestinationURL: home)
        let hard = try write(root, "\(UUID())/hard.pdf")
        try fm.linkItem(at: hard, to: home.appending(path: "other.pdf"))
        let service = aged(home)
        let report = try service.scan { _ in false }
        XCTAssertTrue(report.items.isEmpty)
        XCTAssertGreaterThan(report.skipped, 0)
        try write(root, "\(UUID())/new.pdf")
        let selected = try service.scan { _ in false }.items
        XCTAssertEqual(selected.count, 1)
        let saved = home.appending(path: "relocated")
        try fm.moveItem(at: root, to: saved)
        try fm.createSymbolicLink(at: root, withDestinationURL: saved)
        XCTAssertTrue(try service.scan { _ in false }.unavailable)
        XCTAssertNotNil(service.clean(selected, isRunning: { _ in false }) { _ in XCTFail(); return nil }.first?.failure)
    }

    func testMailReopenedOpenFileAndChangedDownloadBlockMoves() throws {
        let home = try fixture()
        let copy = try write(home, "\(path)/\(UUID())/edit.docx")
        let service = aged(home)
        let running = try service.scan { $0 == "com.apple.mail" }
        XCTAssertTrue(running.running)
        XCTAssertTrue(running.items.isEmpty)
        let selected = try service.scan { _ in false }.items
        XCTAssertEqual(selected.count, 1)
        let fail: (URL) -> TrashRecovery? = { _ in XCTFail("Unexpected move"); return nil }
        XCTAssertNotNil(service.clean(selected, isRunning: { _ in true }, move: fail).first?.failure)
        let handle = try FileHandle(forReadingFrom: copy)
        defer { try? handle.close() }
        XCTAssertNotNil(service.clean(selected, isRunning: { _ in false }, move: fail).first?.failure)
        try handle.close()
        try Data("my edits".utf8).write(to: copy, options: .atomic)
        XCTAssertNotNil(service.clean(selected, isRunning: { _ in false }, move: fail).first?.failure)
    }
}
