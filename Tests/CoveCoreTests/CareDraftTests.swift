import Foundation
import XCTest
import os
@testable import CoveCore

final class CareDraftTests: XCTestCase {
    private func prepare() throws -> URL {
        let home = try fixture()
        for folder in ["Library/Application Support", "Library/Logs", "Library/Caches", "Downloads", "Documents"] {
            try FileManager.default.createDirectory(at: home.appending(path: folder), withIntermediateDirectories: true)
        }
        return home
    }

    private func write(_ url: URL, byte: UInt8 = 42) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(repeating: byte, count: 8192).write(to: url, options: .atomic)
        try fm.setAttributes([.modificationDate: Date(timeIntervalSince1970: 10)], ofItemAtPath: url.path)
    }

    private func picks(_ sections: [SmartCleanup.Section]) -> [URL: Int64] {
        Dictionary(uniqueKeysWithValues: sections.flatMap(\.items).map { ($0.url, $0.bytes) })
    }

    func testDeepPreviewRestoresPositionAndRechecksOnlyMarksWithCurrentExclusions() async throws {
        let home = try prepare()
        let first = home.appending(path: "Library/Logs/first.log")
        let second = home.appending(path: "Library/Logs/second.log")
        let cache = home.appending(path: "Library/Caches/Google/Chrome/Default/Cache/Cache_Data/item")
        for url in [first, second, cache] { try write(url) }
        let pages = OSAllocatedUnfairLock(initialState: [SmartCleanup.Section]())
        var options = CareOptions(includeIntegrity: false)
        options.excluded = CareOptions.standard.subtracting([.cleanup, .browser])
        let prior = try await CareScanTests.scan(home, options: options, preview: {
            if case .review(let section) = $0 { pages.withLock { $0.append(section) } }
        })
        let sections = pages.withLock { $0 }
        let marked = picks(sections)
        XCTAssertEqual(marked.count, 3)
        let position = CareDraft.Position(category: .logs, search: "first", sort: "age", page: 1, anchor: first)
        let original = try await CoveCore.Scanner(home: home).saveCareDraft(
            sections: sections, picks: marked, options: options, position: position)
        var scanner = CoveCore.Scanner(home: home)
        let saved = try await scanner.careDraft()
        let draft = try XCTUnwrap(saved)
        XCTAssertEqual(draft.id, original.id)
        XCTAssertEqual(draft.count, 3)
        XCTAssertFalse(draft.isQuick)
        XCTAssertEqual(draft.position, position)
        let browsers = BrowserStorage(home: home)
        XCTAssertThrowsError(try draft.resume(using: scanner, report: prior, browsers: browsers, isRunning: { _ in false }))
        try write(home.appending(path: "Library/Logs/never-marked.log"))
        let fresh = try await CareScanTests.scan(home, options: options)
        let review = try draft.resume(using: scanner, report: fresh, browsers: browsers, isRunning: { _ in false })
        XCTAssertEqual(review.picks, marked)
        try write(second)
        scanner.ignored.insert(first)
        XCTAssertThrowsError(try draft.resume(using: scanner, report: fresh, browsers: browsers, isRunning: { _ in false }))
        let updated = try await CareScanTests.scan(home, options: options, ignoring: scanner.ignored)
        let changed = try draft.resume(using: scanner, report: updated, browsers: browsers,
                                       isRunning: { $0 == "com.google.Chrome" })
        XCTAssertTrue(changed.picks.isEmpty)
        for reason in ["Ignored", "Changed", "Busy"] { XCTAssertTrue(changed.notice.contains(reason), changed.notice) }
        for url in [first, second, cache] { XCTAssertTrue(FileManager.default.fileExists(atPath: url.path)) }
    }

    func testRechecksKeeperIdentityMetadataAndScopeWithoutLosingOtherChoices() async throws {
        let home = try prepare()
        let scanner = CoveCore.Scanner(home: home)
        let browsers = BrowserStorage(home: home)
        for name in ["a", "b"] { try write(home.appending(path: "Downloads/" + name)) }
        let old = home.appending(path: "Downloads/old.pdf")
        try write(old, byte: 99)
        var options = CareOptions(includeIntegrity: false)
        options.excluded = CareOptions.standard.subtracting([.files, .duplicates])
        let original = try await CareScanTests.scan(home, options: options)
        let sections = original.cleanup.sections
        let keeper = try XCTUnwrap(sections.flatMap(\.items).compactMap(\.keeper).first)
        let marked = picks(sections)
        XCTAssertEqual(marked.count, 2)
        XCTAssertNil(marked[keeper.url])
        let draft = try await scanner.saveCareDraft(sections: sections, picks: marked, options: options, position: .init())
        func resume(_ report: CareReport) throws -> Set<URL> {
            Set(try draft.resume(using: scanner, report: report, browsers: browsers, isRunning: { _ in false }).picks.keys)
        }
        let fresh = try await CareScanTests.scan(home, options: options)
        XCTAssertEqual(try resume(fresh), Set(marked.keys))
        var ignoring = scanner
        ignoring.ignored.insert(keeper.url)
        let ignored = try await CareScanTests.scan(home, options: options, ignoring: ignoring.ignored)
        let reduced = try draft.resume(using: ignoring, report: ignored, browsers: browsers, isRunning: { _ in false })
        XCTAssertEqual(Set(reduced.picks.keys), [old])
        XCTAssertTrue(reduced.notice.contains("Ignored"))
        try Data("protected".utf8).withUnsafeBytes {
            guard setxattr(keeper.url.path, "org.example.fixture", $0.baseAddress, $0.count, 0, XATTR_NOFOLLOW) == 0
            else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        }
        XCTAssertEqual(try resume(fresh), [old])
        let protected = try await CareScanTests.scan(home, options: options)
        XCTAssertEqual(protected.smart.duplicates?.groups.first?.copyProtection, .different)
        XCTAssertEqual(try resume(protected), [old])
        try write(keeper.url)
        let swapped = try await CareScanTests.scan(home, options: options)
        XCTAssertEqual(picks(swapped.cleanup.sections).count, 2)
        XCTAssertEqual(try resume(swapped), [old])
        options.fileFolders = [home.appending(path: "Documents", directoryHint: .isDirectory)]
        let narrower = try await CareScanTests.scan(home, options: options)
        XCTAssertTrue(try resume(narrower).isEmpty)
    }

    func testInstallersRequireDownloadsEvenWithCleanupEnabled() async throws {
        let home = try prepare()
        let installer = home.appending(path: "Downloads/Setup.dmg")
        let log = home.appending(path: "Library/Logs/old.log")
        try write(installer)
        try write(log)
        var options = CareOptions(includeIntegrity: false)
        options.excluded = CareOptions.standard.subtracting([.cleanup])
        let original = try await CareScanTests.scan(home, options: options)
        let sections = original.cleanup.sections
        let marked = picks(sections)
        XCTAssertEqual(Set(marked.keys), [installer, log])
        let scanner = CoveCore.Scanner(home: home)
        let draft = try await scanner.saveCareDraft(sections: sections, picks: marked, options: options, position: .init())
        let browsers = BrowserStorage(home: home)
        let fresh = try await CareScanTests.scan(home, options: options)
        XCTAssertEqual(try draft.resume(using: scanner, report: fresh, browsers: browsers, isRunning: { _ in false }).picks, marked)
        for folders in [[], [home.appending(path: "Documents", directoryHint: .isDirectory)]] {
            options.fileFolders = folders
            let narrowed = try await CareScanTests.scan(home, options: options)
            let review = try draft.resume(using: scanner, report: narrowed, browsers: browsers, isRunning: { _ in false })
            XCTAssertEqual(Set(review.picks.keys), [log])
            do {
                _ = try await scanner.saveCareDraft(sections: sections, picks: marked, options: options,
                                                     position: .init(), replacing: draft)
                XCTFail("Must not save installer hints outside the current scope")
            } catch SpaceInventory.Failure.selection {}
        }
    }

    func testQuickChoicesRequireAnotherQuickScanAndUnchangedDraft() async throws {
        let home = try prepare()
        try write(home.appending(path: "Library/Logs/sample.log"))
        let scanner = CoveCore.Scanner(home: home)
        let browsers = BrowserStorage(home: home)
        var quick = CareOptions.quick
        quick.excluded = CareOptions.standard.subtracting([.cleanup])
        let initial = try await CareScanTests.scan(home, options: quick)
        let marked = picks(initial.cleanup.sections)
        XCTAssertEqual(marked.count, 1)
        let draft = try await scanner.saveCareDraft(sections: initial.cleanup.sections, picks: marked,
                                                      options: quick, position: .init(category: .logs))
        let fresh = try await CareScanTests.scan(home, options: quick)
        XCTAssertEqual(try draft.resume(using: scanner, report: fresh, browsers: browsers, isRunning: { _ in false }).picks, marked)
        var deep = CareOptions(includeIntegrity: false)
        deep.excluded = quick.excluded
        let different = try await CareScanTests.scan(home, options: deep)
        XCTAssertThrowsError(try draft.resume(using: scanner, report: different, browsers: browsers, isRunning: { _ in false }))
        _ = try await scanner.saveCareDraft(sections: [], picks: [:], options: quick, position: .init(), replacing: draft)
        XCTAssertThrowsError(try draft.resume(using: scanner, report: fresh, browsers: browsers, isRunning: { _ in false }))
    }

    func testQuickExpiryPositionValidationAndStaleRecovery() async throws {
        let home = try prepare()
        let path = home.appending(path: "Library/Application Support/DiskCove/CareDraft.json")
        let scanner = CoveCore.Scanner(home: home)
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        for position in [CareDraft.Position(page: -1), .init(sort: "bad"), .init(anchor: home.deletingLastPathComponent()),
                         .init(search: String(repeating: "x", count: 1025))] {
            do {
                _ = try await scanner.saveCareDraft(sections: [], picks: [:], options: .quick, position: position, now: now)
                XCTFail("Invalid position")
            } catch SpaceInventory.Failure.selection {}
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: path.path))
        let first = try await scanner.saveCareDraft(sections: [], picks: [:], options: .quick, position: .init(), now: now)
        XCTAssertTrue(first.isQuick)
        XCTAssertEqual(try XCTUnwrap(metadata(path)).st_mode & 0o777, 0o600)
        let next = try await scanner.saveCareDraft(sections: [], picks: [:], options: .quick,
                                                    position: .init(sort: "name"), replacing: first, now: now)
        do { try await scanner.forgetCareDraft(first); XCTFail("Replaced draft") } catch SupportFile.Failure.stale {}
        do { try await scanner.forgetDamagedCareDraft(); XCTFail("Healthy draft") } catch SupportFile.Failure.stale {}
        let valid = try await scanner.careDraft(now: now + 604_799)
        XCTAssertEqual(valid?.id, next.id)
        let expired = try await scanner.careDraft(now: now + 604_800)
        XCTAssertNil(expired)
        XCTAssertFalse(FileManager.default.fileExists(atPath: path.path))
        try Data("invalid".utf8).write(to: path)
        do { _ = try await scanner.careDraft(now: now); XCTFail("Corrupt draft") } catch SupportFile.Failure.storage {}
        try await scanner.forgetDamagedCareDraft()
        XCTAssertFalse(FileManager.default.fileExists(atPath: path.path))
    }
}
