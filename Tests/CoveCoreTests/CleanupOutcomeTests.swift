import XCTest
import CoveCore

final class CleanupOutcomeTests: XCTestCase {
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
