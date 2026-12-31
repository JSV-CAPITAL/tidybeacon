import Foundation
import XCTest
@testable import CoveCore

final class DuplicateIndexTests: XCTestCase {
    func testReopenRankReuseAndKeeperReplacement() throws {
        let home = try fixture(), root = home.appending(path: "Downloads", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: home.appending(path: "Library/Application Support"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        for n in 0..<6 {
            try Data(repeating: UInt8(n/2), count: 8192 * (1+n/2)).write(to: root.appending(path: "\(n).txt"))
        }
        try FileManager.default.createSymbolicLink(at: root.appending(path: "link.txt"), withDestinationURL: root.appending(path: "1.txt"))
        func run(_ action: DuplicateIndex.Action) throws -> Report {
            try XCTUnwrap(Scanner(home: home).duplicatePass(root, action: action, limit: 2))
        }
        var result = try run(.resume)
        XCTAssertFalse(try XCTUnwrap(result.duplicateIndex).complete)
        XCTAssertTrue(result.groups.isEmpty)
        for _ in 0..<10 where result.duplicateIndex?.complete == false { result = try run(.resume) }
        XCTAssertEqual(result.groups.count, 3)
        XCTAssertEqual(result.excluded, 1)
        XCTAssertEqual(result.groups.first?.files.first?.size, 24576)
        let pair = try XCTUnwrap(result.groups.first?.files)
        let plan = try XCTUnwrap(TrashPlan(report: result, selection: [pair[0].url]))
        XCTAssertNil(TrashPlan(report: result, selection: Set(pair.map(\.url))))
        try Data(repeating: 33, count: 24576).write(to: pair[1].url)
        XCTAssertNotNil(plan.execute { _ in XCTFail("Changed keeper") }.first?.failure)
        XCTAssertEqual(try run(.page(0)).groups.count, 2)
        result = try run(.refresh)
        for _ in 0..<10 where result.duplicateIndex?.complete == false { result = try run(.resume) }
        XCTAssertEqual(result.duplicateIndex?.reused, 5)
        XCTAssertEqual(result.groups.count, 2)
        XCTAssertNil(try Scanner(home: home).duplicatePass(root, action: .resume, now: .now.addingTimeInterval(604801)))
        XCTAssertNil(try Scanner(home: home).duplicatePass(nil, action: .forget))
    }

    func testPagingAndOversizedGroupsLockSharedKeeper() throws {
        let home = try fixture(), root = home.appending(path: "Downloads", directoryHint: .isDirectory)
        let fm = FileManager.default
        try fm.createDirectory(at: home.appending(path: "Library/Application Support"), withIntermediateDirectories: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        for i in 0..<147 {
            let value = i < 129 ? 0 : (i-129)/2 + 1
            try Data(repeating: UInt8(value), count: 4096).write(to: root.appending(path: "\(i).txt"))
        }
        let scanner = Scanner(home: home)
        let partial = try XCTUnwrap(scanner.duplicatePass(root, action: .resume))
        XCTAssertEqual(partial.duplicateIndex?.remaining, 19)
        XCTAssertTrue(partial.groups.isEmpty)
        let first = try XCTUnwrap(scanner.duplicatePass(root, action: .resume))
        let last = try XCTUnwrap(scanner.duplicatePass(root, action: .page(1)))
        XCTAssertEqual(first.duplicateIndex?.oversized, 1)
        XCTAssertEqual(first.groups.count, 8)
        XCTAssertEqual(last.groups.count, 3)
        XCTAssertEqual(Set((first.groups + last.groups).flatMap(\.files).map(\.url)).count, 147)
        let locked = try XCTUnwrap(first.groups.first?.splitKeeper)
        XCTAssertEqual(first.groups[1].splitKeeper, locked)
        XCTAssertNil(TrashPlan(report: first, selection: [locked]))
        let picks = CopySelection.newest.select(in: first.groups, addingTo: [:])
        XCTAssertNil(picks[locked])
        let earlier = try DuplicateDraft(report: first, selected: Set(picks.keys))
        let all = CopySelection.oldest.select(in: last.groups, addingTo: picks)
        let draft = try DuplicateDraft(report: last, selected: Set(all.keys), prior: earlier)
        XCTAssertEqual(draft.count, 137)
        _ = try scanner.duplicatePass(root, action: .save(draft))
        let restored = try XCTUnwrap(Scanner(home: home).duplicatePass(root, action: .restore))
        let valid = try XCTUnwrap(restored.duplicateIndex?.restored)
        XCTAssertEqual(restored.duplicateIndex?.page, 1)
        XCTAssertEqual(try valid.review(restored, scanner: scanner).files.count, 137)
        var query = DuplicateIndex.Query()
        query.text = "128.TXT"
        query.filter = .split
        let filtered = try XCTUnwrap(scanner.duplicatePass(root, action: .page(0), query: query))
        XCTAssertEqual(filtered.groups.count, 2)
        try Data([3,2,1]).write(to: locked)
        XCTAssertThrowsError(try valid.review(restored, scanner: scanner))
        let after = try scanner.duplicatePass(root, action: .restore)
        XCTAssertEqual(after?.duplicateIndex?.restored?.count, 9)
        XCTAssertFalse(try XCTUnwrap(scanner.duplicatePass(root, action: .discard)?.duplicateIndex).hasDraft)
    }

    func testPartialIndexRefusesFolderMutationAndDropsChangedScope() throws {
        let home = try fixture(), root = home.appending(path: "Downloads", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: home.appending(path: "Library/Application Support"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        var scanner = Scanner(home: home)
        for n in 0..<3 { try Data([1]).write(to: root.appending(path: "\(n).txt")) }
        _ = try scanner.duplicatePass(root, action: .resume, limit: 1)
        try Data([1]).write(to: root.appending(path: "new.txt"))
        XCTAssertThrowsError(try scanner.duplicatePass(root, action: .resume))
        scanner.ignored = IgnoreList(paths: [root.appending(path: "new.txt").path])
        XCTAssertNil(try scanner.duplicatePass(root, action: .resume))
        let auto = try scanner.scanDuplicates(root, action: .refresh, limit: 1) { _,_ in }
        XCTAssertEqual(auto?.ignored, 1)
        XCTAssertEqual(auto?.groups.first?.files.count, 3)
        XCTAssertTrue(auto?.duplicateIndex?.complete == true)
    }
}
