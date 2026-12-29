import Foundation
import os
import XCTest
@testable import CoveCore

final class FileUseTests: XCTestCase {
    func testOnlyCompleteMatchesIdentifyAnOpenProcess() {
        var holders = [pid_t]()
        let match = "p42\nf2\ni7\np55\nf4\ni8\n"
        XCTAssertEqual(parseOpenInodes(Data(match.utf8), status: 0) { holders.append($0) }, [7, 8])
        XCTAssertNil(parseOpenInodes(Data((match + "warning\n").utf8), status: 1) { holders.append($0) })
        XCTAssertNil(parseOpenInodes(Data("p57\nf4\n".utf8), status: 0) { holders.append($0) })
        XCTAssertEqual(parseOpenInodes(Data(), status: 1) { holders.append($0) }, [])
        XCTAssertEqual(holders, [42])
        XCTAssertTrue(FileUseChecks().blockingApps.isEmpty)
    }

    func testBlockingAppRejectsReusedPIDsAndUnsafeNames() {
        func sample(_ start: UInt64) -> AppUsage {
            AppUsage(pid: 42, startSeconds: start, startMicros: 1, sampled: 100, busy: 1, residentBytes: 1)
        }
        let checked = Date(timeIntervalSince1970: 20)
        let old = sample(10), new = sample(21)
        XCTAssertEqual(FileUseChecks.blockingName("Editor", sample: old, live: old, checked: checked), "Editor")
        XCTAssertNil(FileUseChecks.blockingName("Editor", sample: old, live: new, checked: checked))
        XCTAssertNil(FileUseChecks.blockingName("Editor", sample: new, live: new, checked: checked))
        for name in ["", "  ", "/bin/tool", "Editor\nOther", "Text\u{202E}hidden", String(repeating: "x", count: 101)] {
            XCTAssertNil(FileUseChecks.blockingName(name, sample: old, live: old, checked: checked))
        }
    }

    func testLoadAdviceRequiresAnElevatedKnownReading() {
        XCTAssertNil(FileUseChecks.highLoadAdvice(load: .nan, processors: 8))
        XCTAssertNil(FileUseChecks.highLoadAdvice(load: 20, processors: 0))
        XCTAssertNil(FileUseChecks.highLoadAdvice(load: 8, processors: 8))
        XCTAssertNotNil(FileUseChecks.highLoadAdvice(load: 20, processors: 8))
    }

    func testSystemFilePressureIsIndependentOfLoadAndUnavailableReadings() {
        typealias Pressure = FileUseChecks.Pressure
        let missing = Pressure(load: .nan, processors: 8, openFiles: -1, limit: 0)
        XCTAssertNil(missing.busy)
        XCTAssertNil(missing.filePercent)
        XCTAssertNil(missing.warning)
        let busy = Pressure(load: 10, processors: 8, openFiles: nil, limit: 100)
        XCTAssertEqual(busy.busy, true)
        XCTAssertNil(busy.filePercent)
        XCTAssertNotNil(busy.warning)
        let high = Pressure(load: 2, processors: 8, openFiles: 900, limit: 1_000)
        XCTAssertEqual(high.busy, false)
        XCTAssertEqual(high.filePercent, 90)
        XCTAssertNotNil(high.warning)
        let recovered = Pressure(load: 8, processors: 8, openFiles: 899, limit: 1_000)
        XCTAssertEqual(recovered.filePercent, 89)
        XCTAssertNil(recovered.warning)
    }

    func testProbeDisplaysElapsedTimeAndOnlySafeLeafNames() {
        let check = FileUseChecks.Probe(item: URL(filePath: "/private/parent/sample.log"),
                                        start: ContinuousClock.now - .seconds(6))
        XCTAssertEqual(check.name, "sample.log")
        XCTAssertGreaterThanOrEqual(check.elapsedSeconds, 6)
        XCTAssertEqual(FileUseChecks.timeoutSeconds, 25)
        XCTAssertEqual(FileUseChecks.Probe(item: URL(filePath: "/payload/\u{202E}txt")).name, "Selected item")
        XCTAssertEqual(FileUseChecks.Probe(item: nil).name, "Trash on this volume")
    }

    func testAmbiguityAndPermissionsNeverApprove() {
        for (output, status, reason) in [
            ("", 0, FileUseFailure.unverified), ("p1\nf2\ni7", 1, .unverified),
            ("warning\n", 1, .unverified), ("lsof: Operation not permitted\n", 1, .permission),
            ("lsof: Permission denied\n", 1, .permission)
        ] {
            XCTAssertThrowsError(try FileUseChecks.result(Data(output.utf8), status: Int32(status))) {
                XCTAssertEqual($0 as? FileUseFailure, reason)
            }
        }
    }

    func testTimeoutDefersOnlyThisOperationAndDoesNotMove() throws {
        let home = try fixture()
        let root = home.appending(path: "Library/Containers/com.apple.mail/Data/Library/Mail Downloads/\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let copy = root.appending(path: "message.pdf")
        try Data(repeating: 1, count: 4096).write(to: copy)
        let service = MailDownloads(home: home, now: { .now.addingTimeInterval(32 * 86_400) })
        let items = try service.scan { _ in false }.items
        XCTAssertEqual(items.count, 1)
        let attempts = OSAllocatedUnfairLock(initialState: 0)
        let checks = FileUseChecks(progress: {
            XCTAssertEqual(FileUseChecks.current?.activeProbe?.name, root.lastPathComponent)
            attempts.withLock { $0 += 1 }
        })
        try FileUseChecks.$current.withValue(checks) {
            XCTAssertThrowsError(try FileUseChecks.query(["+D", root.path], shouldStop: { false },
                                                         stopOnMatch: true, timeout: .zero, item: root)) {
                XCTAssertEqual($0 as? FileUseFailure, .timedOut)
            }
            XCTAssertNil(checks.activeProbe)
            let held = service.clean(items, isRunning: { _ in false }) { _ in XCTFail("Unexpected move"); return nil }
            XCTAssertEqual(held.first?.fileUseFailure, .deferred)
            XCTAssertEqual(attempts.withLock { $0 }, 1)
            XCTAssertTrue(FileManager.default.fileExists(atPath: copy.path))
        }
        try FileUseChecks.$current.withValue(FileUseChecks()) {
            try FileUseChecks.requireIdle(copy, regularFile: true)
            let handle = try FileHandle(forReadingFrom: copy)
            defer { try? handle.close() }
            XCTAssertThrowsError(try FileUseChecks.requireIdle(copy, regularFile: true)) {
                XCTAssertEqual($0 as? FileUseFailure, .inUse)
            }
        }
    }

    func testCancellationAbortsActiveProbe() throws {
        let home = try fixture()
        let stopped = OSAllocatedUnfairLock(initialState: false)
        let checks = FileUseChecks(shouldStop: { stopped.withLock { $0 } }, progress: { stopped.withLock { $0 = true } })
        try FileUseChecks.$current.withValue(checks) {
            XCTAssertThrowsError(try FileUseChecks.requireIdle(home)) {
                XCTAssertEqual($0 as? FileUseFailure, .cancelled)
            }
            XCTAssertNil(checks.activeProbe)
        }
    }

    func testCombinedModelAndLockCheckCoversBothTrees() throws {
        let model = try fixture(), locks = try fixture()
        for root in [model, locks] { try Data([0]).write(to: root.appending(path: "file")) }
        for root in [model, locks] {
            let handle = try FileHandle(forReadingFrom: root.appending(path: "file"))
            defer { try? handle.close() }
            XCTAssertThrowsError(try FileUseChecks.requireIdle(model, locks: locks)) {
                XCTAssertEqual($0 as? FileUseFailure, .inUse)
            }
        }
        try FileUseChecks.requireIdle(model, locks: locks)
    }
}
