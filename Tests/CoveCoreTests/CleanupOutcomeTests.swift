import XCTest
@testable import CoveCore

final class CleanupOutcomeTests: XCTestCase {
    func testHeldFilesCountOnceAsSkippedAndNeverContributeBytes() throws {
        let home = try fixture()
        let item = ToolItem(url: home.appending(path: "Sample"), bytes: 99, label: "Sample")
        let results: [ActivityRecord] = [.tool(.held(item, .timedOut)), .tool(.held(item, .deferred)),
                                         .init(.trash, title: "Kept", bytes: 20, failure: "Changed"),
                                         .init(.trash, title: "Moved", bytes: 7)]
        let cleanup = try XCTUnwrap(CleanupOutcome(results, skipped: 1))
        XCTAssertEqual(cleanup.completed, 1)
        XCTAssertEqual(cleanup.amount, 7)
        XCTAssertEqual(cleanup.failed, 1)
        XCTAssertEqual(cleanup.skipped, 3)
        let smart = CareOutcome(results + [.init(.upgrade, title: "App", updateSkip: "Running")],
                                planned: 6, before: nil, after: nil, outstanding: [])
        XCTAssertEqual(smart.completed, 1)
        XCTAssertEqual(smart.allocation, 7)
        XCTAssertEqual(smart.failed, 1)
        XCTAssertEqual(smart.skipped, 4)
        XCTAssertTrue(results[0].failed)
        XCTAssertNil(CleanupOutcome(Array(results.prefix(2)))?.amount)
    }

    func testTimingAndVolumeReadingsRequireUsableSamples() {
        XCTAssertNil(CleanupOutcome.remaining(total: 10, processed: 1, elapsed: 8))
        XCTAssertNil(CleanupOutcome.remaining(total: 10, processed: 10, elapsed: 8))
        XCTAssertNil(CleanupOutcome.remaining(total: 10, processed: 3, elapsed: .infinity))
        XCTAssertEqual(CleanupOutcome.remaining(total: 10, processed: 4, elapsed: 8), 12)
        let result = CleanupOutcome([ActivityRecord(.permanent, title: "Test", bytes: 30)],
                                    before: .init(available: 20, total: 100), after: .init(available: 37, total: 100))
        XCTAssertEqual(result?.freeBefore, 20)
        XCTAssertEqual(result?.freeAfter, 37)
        XCTAssertEqual(result?.freeSpaceChange, 17)
    }

    func testMixedRunCountsOnlyConfirmedWorkAndSeparatesTrashFromDiskSpace() {
        let results = [ActivityRecord(.trash, title: "Log", bytes: 90),
                       ActivityRecord(.trash, title: "Busy", bytes: 40, failure: "Still open"),
                       ActivityRecord(.upgrade, title: "One"),
                       ActivityRecord(.upgrade, title: "Two", updateSkip: "Quit first"),
                       ActivityRecord(.startupOff, title: "Agent"),
                       ActivityRecord(.definitions, title: "ClamAV", failure: "Offline")]
        let outcome = CareOutcome(results, planned: 7, before: .init(available: 100, total: 500),
                                  after: .init(available: 88, total: 500), outstanding: ["Unverified apps"])
        XCTAssertEqual(outcome.completed, 3)
        XCTAssertEqual(outcome.failed, 2)
        XCTAssertEqual(outcome.skipped, 2)
        XCTAssertEqual(outcome.allocation, 90)
        XCTAssertEqual(outcome.freeSpaceChange, -12)
        XCTAssertEqual(outcome.outstanding, ["Unverified apps"])
        XCTAssertEqual(CleanupOutcome([], skipped: 1, emptyKind: .permanent)?.kind, .permanent)
        XCTAssertEqual(CleanupOutcome([.init(.permanent, title: "Discard", bytes: 7)])?.amount, 7)
    }

    func testObservedCapacityIsSeparateFromTrashBytesAndMayDecrease() throws {
        let records = [ActivityRecord(.trash, title: "Cache", bytes: 800)]
        let before = StorageTrend.Point(available: 200, total: 1000)
        let outcome = CleanupOutcome(records, before: before, after: .init(available: 190, total: 1000))
        XCTAssertEqual(outcome?.freeSpaceChange, -10)
        XCTAssertEqual(outcome?.amount, 800)
        XCTAssertNil(CleanupOutcome(records, before: before, after: .init(available: 500, total: 2000))?.freeSpaceChange)
        XCTAssertNil(CleanupOutcome(records, before: nil, after: before)?.freeSpaceChange)
    }

    func testPartialFailureOnlyCountsConfirmedMoves() throws {
        let result = try XCTUnwrap(CleanupOutcome([
            ActivityRecord(.trash, title: "A", bytes: 12),
            ActivityRecord(.trash, title: "B", bytes: 100, failure: "Changed"),
            ActivityRecord(.trash, title: "C", bytes: 8)
        ]))
        XCTAssertEqual(result.completed, 2)
        XCTAssertEqual(result.failed, 1)
        XCTAssertEqual(result.amount, 20)
    }

    func testMissingOrUnconfirmedSizesAreNeverReportedAsSavings() {
        let prune = ActivityRecord(.docker, title: "Build cache", bytes: 0)
        let failed = ActivityRecord(.cloud, title: "A", bytes: 10, failure: "Unconfirmed")
        XCTAssertNil(CleanupOutcome([]))
        XCTAssertEqual(CleanupOutcome([prune])?.amount, 0)
        XCTAssertNil(CleanupOutcome([failed])?.amount)
        XCTAssertNil(CleanupOutcome([prune, failed]))
        let updates = CleanupOutcome([ActivityRecord(.upgrade, title: "App"),
                                      ActivityRecord(.upgrade, title: "Busy", updateSkip: "Running"),
                                      ActivityRecord(.upgrade, title: "Changed", failure: "Changed")])
        XCTAssertNil(updates?.amount)
        XCTAssertEqual(updates?.completed, 1)
        XCTAssertEqual(updates?.failed, 1)
        XCTAssertEqual(updates?.skipped, 1)
        XCTAssertNil(CleanupOutcome.total([1, nil]))
        XCTAssertNil(CleanupOutcome.total([Int64.max, 1] as [Int64?]))
    }
}
