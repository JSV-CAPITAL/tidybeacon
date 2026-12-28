import Darwin
import Foundation
import XCTest
@testable import CoveCore

final class ScreenCapturesTests: XCTestCase {
    @discardableResult
    private func write(_ root: URL, _ name: String, tag: Bool? = nil, date: Date? = nil) throws -> URL {
        let url = root.appending(path: name, directoryHint: .notDirectory)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(name.utf8).write(to: url)
        if let tag {
            let encoded = try PropertyListSerialization.data(fromPropertyList: tag, format: .binary, options: 0)
            try encoded.withUnsafeBytes { bytes in
                guard setxattr(url.path, "com.apple.metadata:kMDItemIsScreenCapture",
                               bytes.baseAddress, bytes.count, 0, XATTR_NOFOLLOW) == 0
                else { throw CocoaError(.fileWriteUnknown) }
            }
        }
        if let date { try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: url.path) }
        return url
    }

    func testCapturesIncludeSingletonsAndDistinguishMetadataFromFilenameHints() async throws {
        let home = try fixture()
        let root = home.appending(path: "Desktop", directoryHint: .isDirectory)
        let tagged = try write(root, "Renamed.HEIC", tag: true)
        let shot = try write(root, "Screen Shot 2026-11-29 at 13.20.02.png")
        let recording = try write(root, "Screen Recording 2026-09-19 at 12.14.11.MOV")
        try write(root, "Screenshot 12.png", tag: false)
        for name in ["IMG_145.mov", "my screenshot 21.png", "screenshot notes.jpg", "Screenshot 09.app.exe",
                     "Screen Recording 03.jpg", "screenshot 019.mov", "Photo.photoslibrary/Screenshot 1.png"] {
            try write(root, name)
        }
        let report = try CoveCore.Scanner(home: home).scan(.files(root))
        let captures = try await ScreenCaptures.identify(in: report)
        let groups = await captures.groups(in: report, query: FileQuery(), modified: nil)
        let all = try XCTUnwrap(groups[.all])
        XCTAssertEqual(Set(all.files.map(\.url)), [tagged, shot, recording])
        XCTAssertEqual(all.total, all.files.reduce(0) { $0 + $1.allocated })
        XCTAssertEqual(groups[.screenshots]?.files.count, 2)
        XCTAssertEqual(groups[.smaller]?.files.map(\.url), [recording])
        XCTAssertEqual(ScreenCaptures.Category.recording(allocated: 99_999_999), .smaller)
        XCTAssertEqual(ScreenCaptures.Category.recording(allocated: 100_000_000), .large)
        for item in all.files {
            XCTAssertEqual(captures.evidence(for: item), item.url == tagged ? .tag : .filename)
        }
        XCTAssertNil(TrashPlan(report: report, selection: []))
    }

    func testModifiedRangeIncludesEntireLastDayAndRespectsSearchAndOrder() async throws {
        let home = try fixture()
        let root = home.appending(path: "Desktop", directoryHint: .isDirectory)
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "America/Los_Angeles"))
        let date = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 3, day: 8, hour: 10)))
        let day = try XCTUnwrap(calendar.dateInterval(of: .day, for: date))
        let first = try write(root, "Notes/Screenshot 1.png", date: day.start)
        let last = try write(root, "Notes/Screenshot 2.png", date: day.end - 1)
        try write(root, "Notes/Screenshot 3.png", date: day.end)
        try write(root, "Screen_Recording_25.mp4", date: date)
        let report = try CoveCore.Scanner(home: home).scan(.files(root))
        let captures = try await ScreenCaptures.identify(in: report)
        var query = FileQuery()
        query.order = .oldest
        query.search = "notes"
        let oldest = await captures.groups(in: report, query: query, modified: date...date, calendar: calendar)
        XCTAssertEqual(oldest[.all]?.files.map(\.url), [first, last])
        query.order = .newest
        let newest = await captures.groups(in: report, query: query, modified: date...date, calendar: calendar)
        XCTAssertEqual(newest[.all]?.files.map(\.url), [last, first])
    }

    func testChangedIgnoredAndIncompleteFilesCannotEnterReviewOrMove() async throws {
        let home = try fixture()
        let root = home.appending(path: "Desktop", directoryHint: .isDirectory)
        let changed = try write(root, "Screenshot 1.png")
        let ignored = try write(root, "Screenshot 2.png")
        let selected = try write(root, "ScreenRecording_2026.mov")
        try write(root, "transfer.download/Screenshot 3.png")
        try FileManager.default.createSymbolicLink(at: root.appending(path: "Screenshot 4.png"), withDestinationURL: selected)
        var scanner = CoveCore.Scanner(home: home)
        scanner.ignored = IgnoreList(paths: [ignored.path])
        let report = try scanner.scan(.files(root))
        try Data("new file".utf8).write(to: changed, options: .atomic)
        let captures = try await ScreenCaptures.identify(in: report)
        let groups = await captures.groups(in: report, query: FileQuery(), modified: nil)
        XCTAssertEqual(groups[.all]?.files.map(\.url), [selected])
        XCTAssertEqual(captures.skipped, 1)
        let plan = try XCTUnwrap(TrashPlan(report: report, selection: [selected]))
        XCTAssertNotNil(plan.execute(ignoring: IgnoreList(paths: [selected.path])) { _ in XCTFail() }.first?.failure)
        try write(root, selected.lastPathComponent + ".aria2")
        XCTAssertNotNil(plan.execute { _ in XCTFail() }.first?.failure)
        XCTAssertTrue(FileManager.default.fileExists(atPath: selected.path))
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await ScreenCaptures.identify(in: report)
        }
        do { _ = try await task.value; XCTFail("Cancelled capture review returned a result") }
        catch is CancellationError {}
    }
}
