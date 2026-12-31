import Foundation
import XCTest
@testable import CoveCore

final class BackgroundDropTests: XCTestCase {
    private let volume = UUID()
    private let gib: Int64 = 1_073_741_824
    private let start = Date.now - 86_400
    private func prepare(history: Bool = true) throws -> URL {
        let home = try fixture()
        try FileManager.default.createDirectory(at: home.appending(path: "Library/Application Support"),
                                                withIntermediateDirectories: true)
        let helper = BackgroundProtection(home: home)
        try helper.setMode(.enabled)
        var box = AlertInbox()
        box.warnOnDiskLoss = true
        box.keepDiskHistory = history
        try helper.saveInbox(box, replacing: nil)
        return home
    }

    private func sample(_ home: URL, _ step: Int, _ free: Int64, disk: UUID? = nil, reserve: Int = 60,
                        uptime: TimeInterval? = nil, ignored: [String] = [], approved: Bool = false,
                        limit: Int = 50_000) throws {
        let scanner = MalwareScanner(home: home, bin: home.appending(path: "absent"))
        try BackgroundProtection(home: home).check(preferences: ["healthStorageGiB": reserve, "ignoredPaths": ignored],
            now: start + Double(step * 900), freeBytes: free * gib, volume: disk ?? volume,
            totalBytes: 500 * gib, uptime: uptime, thermal: .nominal, scanner: scanner,
            approved: { approved }, folderEntryLimit: limit) { _, _ in
                XCTFail("Unexpected protection check")
                return .init()
            }
    }

    private func enable(_ folders: [TrackedFolder], at home: URL) throws -> AlertInbox {
        let helper = BackgroundProtection(home: home)
        var box = try XCTUnwrap(helper.inbox())
        for folder in folders {
            try FileManager.default.createDirectory(at: folder.location(in: home), withIntermediateDirectories: true)
            try box.setMeasurement(folder, enabled: true, home: home, ignoring: .init())
        }
        try helper.saveInbox(box, replacing: helper.inbox())
        return box
    }

    func testManagedReadingsTrackAllocatedGrowthThroughLowAndForgetOnRevocation() throws {
        let home = try prepare()
        let helper = BackgroundProtection(home: home)
        let folders: [TrackedFolder] = [.docker, .lima, .colima]
        var box = try enable(folders, at: home)
        XCTAssertTrue(box.detailedFolders.isEmpty)
        XCTAssertThrowsError(try box.setResourceTracking(.downloads, enabled: true))
        XCTAssertThrowsError(try box.setResourceTracking(.runs, enabled: true))
        let names = ["Docker.raw", "secret-lima/basedisk", "_disks/secret-profile/datadisk"]
        let urls = try zip(folders, names).map { folder, name in
            try box.setResourceTracking(folder, enabled: true)
            let disk = folder.location(in: home).appending(path: name, directoryHint: .notDirectory)
            try FileManager.default.createDirectory(at: disk.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(repeating: 21, count: 4096).write(to: disk)
            let handle = try FileHandle(forWritingTo: disk)
            try handle.truncate(atOffset: 4_194_304)
            try handle.close()
            return disk
        }
        try helper.saveInbox(box, replacing: helper.inbox())
        try sample(home, 0, 110)
        let before = try urls.map { try XCTUnwrap(metadata($0)).st_blocks * 512 }
        for (i, disk) in urls.enumerated() {
            let handle = try FileHandle(forWritingTo: disk)
            try handle.write(contentsOf: Data(repeating: 37, count: (i + 1) * 65_536))
            try handle.close()
        }
        try sample(home, 1, 85)
        let handle = try FileHandle(forWritingTo: urls[2])
        try handle.write(contentsOf: Data(repeating: 52, count: 524_288))
        try handle.close()
        let low = try urls.map { try XCTUnwrap(metadata($0)).st_blocks * 512 }
        try sample(home, 2, 53)
        try sample(home, 3, 59)
        let drop = try XCTUnwrap(helper.status?.diskHistory().first)
        let rows = drop.managedChanges
        XCTAssertFalse(drop.managedPartial)
        // Sparse writes can tie in allocated blocks even when their logical lengths differ.
        XCTAssertEqual(Set(rows.map(\.folder)), Set(folders))
        XCTAssertEqual(rows.map(\.change), folders.indices.map { low[$0] - before[$0] }.sorted(by: >))
        for i in folders.indices {
            let row = try XCTUnwrap(rows.first { $0.folder == folders[i] })
            XCTAssertEqual(row.before, before[i])
            XCTAssertEqual(row.low, low[i])
        }
        let report = StorageTimeline.Breakdown(drop.event, history: .init(), watching: [], excluding: [], home: home, background: drop)
        XCTAssertEqual(report.net, low.reduce(0, +) - before.reduce(0, +))
        XCTAssertEqual(report.unexplained, 57 * gib - (report.net ?? 0))
        let file = SupportFile(home: home, filename: "BackgroundProtection.json")
        let json = String(decoding: try XCTUnwrap(file.read().data), as: UTF8.self)
        for name in [home.path, "secret-lima", "secret-profile", "Docker.raw", "datadisk"] { XCTAssertFalse(json.contains(name)) }
        let matched = try helper.resourceNames(for: drop.id, ignoring: .init())
        XCTAssertEqual(Set(matched.values), Set(names))
        let first = try XCTUnwrap(rows.first { $0.folder == .colima })
        XCTAssertEqual(helper.inspectResource(first, name: names[2], for: drop.id, ignoring: .init())?.path, urls[2].path)
        XCTAssertNil(helper.inspectResource(first, name: names[2], for: drop.id, ignoring: .init(paths: [urls[2].path])))
        try Data([7]).write(to: urls[2], options: .atomic)
        XCTAssertNil(helper.inspectResource(first, name: names[2], for: drop.id, ignoring: .init()))
        XCTAssertNil(try helper.resourceNames(for: drop.id, ignoring: .init())[first.id])
        var next = try XCTUnwrap(helper.inbox())
        try next.setResourceTracking(.lima, enabled: false)
        try helper.saveInbox(next, replacing: helper.inbox())
        XCTAssertEqual(helper.status?.diskHistory().first?.managedChanges.map(\.folder), rows.filter { $0.folder != .lima }.map(\.folder))
        XCTAssertEqual(helper.status?.diskHistory().first?.measuredFolders, Set(folders))
        try helper.clearDiskHistory()
        XCTAssertThrowsError(try helper.resourceNames(for: drop.id, ignoring: .init()))
        XCTAssertFalse(String(decoding: try XCTUnwrap(file.read().data), as: UTF8.self).contains("resourceBaseline"))
        try helper.setMode(.off)
        XCTAssertEqual(try helper.inbox()?.detailedFolders, [])
    }

    func testLinkedWorktreesAndRunsOnlyCompareMatchingIdentitiesAndNeverCountLinks() throws {
        let home = try prepare()
        let helper = BackgroundProtection(home: home)
        var box = try enable([.runs, .worktrees], at: home)
        let runs = TrackedFolder.runs.location(in: home)
        let worktrees = TrackedFolder.worktrees.location(in: home)
        let run = runs.appending(path: "secret-run")
        let tree = worktrees.appending(path: "secret-tree")
        let fm = FileManager.default
        for dir in [run, tree] { try fm.createDirectory(at: dir, withIntermediateDirectories: false) }
        let outside = home.appending(path: "private")
        try Data(repeating: 4, count: 32_768).write(to: outside)
        try fm.createSymbolicLink(at: tree.appending(path: "external"), withDestinationURL: outside)
        try sample(home, 0, 120)
        try sample(home, 1, 110)
        XCTAssertFalse(try XCTUnwrap(helper.status?.diskHistory().first).hasManagedReadings)
        try box.setResourceTracking(.runs, enabled: true)
        try box.setResourceTracking(.worktrees, enabled: true)
        try helper.saveInbox(box, replacing: helper.inbox())
        try sample(home, 2, 120)
        try fm.moveItem(at: run, to: runs.appending(path: "renamed"))
        try fm.createDirectory(at: run, withIntermediateDirectories: false)
        let payload = tree.appending(path: "scratch.bin")
        try Data(repeating: 8, count: 65_536).write(to: payload)
        try sample(home, 3, 70)
        let drop = try XCTUnwrap(helper.status?.diskHistory().first)
        let report = StorageTimeline.Breakdown(drop.event, history: .init(), watching: [], excluding: [], home: home, background: drop)
        XCTAssertTrue(drop.managedPartial)
        XCTAssertNil(report.unexplained)
        XCTAssertEqual(drop.managedChanges.count, 2)
        let growth = try XCTUnwrap(drop.managedChanges.first)
        XCTAssertEqual(growth.rate, Double(growth.change) * 60 / growth.to.timeIntervalSince(growth.from), accuracy: 0.01)
        XCTAssertEqual(drop.managedChanges.first?.change, try XCTUnwrap(metadata(payload)).st_blocks * 512)
        XCTAssertEqual(Set(try helper.resourceNames(for: drop.id, ignoring: .init()).values), ["secret-tree", "renamed"])
        XCTAssertEqual(try Data(contentsOf: outside).count, 32_768)
        let file = SupportFile(home: home, filename: "BackgroundProtection.json")
        let json = String(decoding: try XCTUnwrap(file.read().data), as: UTF8.self)
        for name in ["secret-run", "secret-tree", "renamed", "scratch.bin", "external"] { XCTAssertFalse(json.contains(name)) }
        try sample(home, 4, 59, ignored: [worktrees.path])
        let changed = try XCTUnwrap(helper.status?.diskHistory().first)
        XCTAssertTrue(changed.managedPartial)
        XCTAssertEqual(changed.managedChanges.map(\.folder), [.runs])
        try helper.prepareForApp(now: start + 8 * 86_400)
        XCTAssertTrue(try XCTUnwrap(helper.status?.diskHistory()).isEmpty)
        XCTAssertFalse(String(decoding: try XCTUnwrap(file.read().data), as: UTF8.self).contains("resourceBaseline"))
    }

    func testResourceLimitsAndInterruptedLowKeepFolderGapAndNeverReuseOldDetails() throws {
        let home = try prepare()
        let helper = BackgroundProtection(home: home)
        var box = try enable([.worktrees], at: home)
        let worktrees = TrackedFolder.worktrees.location(in: home)
        try box.setResourceTracking(.worktrees, enabled: true)
        try helper.saveInbox(box, replacing: helper.inbox())
        for i in 0...BackgroundResources.limit {
            let tree = worktrees.appending(path: "tree-\(i)")
            try FileManager.default.createDirectory(at: tree, withIntermediateDirectories: false)
        }
        var sampled: BackgroundResources?
        XCTAssertThrowsError(try box.sampleFolder(.worktrees, home: home, ignoring: .init(), sample: start,
                                                   started: .now, entryLimit: 3) { sampled = $0 }) {
            XCTAssertEqual($0 as? SpaceInventory.CoverageIssue, .entryLimit)
        }
        XCTAssertEqual(sampled?.partial, true)
        XCTAssertEqual(sampled?.entries.count, 3)
        try sample(home, 0, 120)
        try sample(home, 1, 105)
        let drop = try XCTUnwrap(helper.status?.diskHistory().first)
        XCTAssertTrue(drop.managedPartial)
        XCTAssertEqual(drop.managedChanges.count, BackgroundResources.limit)
        // Invalid exclusions stop the pass immediately after the durable free-space checkpoint.
        try sample(home, 2, 85, ignored: ["relative"])
        let interrupted = try XCTUnwrap(helper.status?.diskHistory().first)
        XCTAssertTrue(interrupted.managedPartial)
        XCTAssertTrue(interrupted.managedChanges.isEmpty)
        XCTAssertTrue(try XCTUnwrap(helper.status).incomplete)
        let report = StorageTimeline.Breakdown(interrupted.event, history: .init(), watching: [],
                                               excluding: [], home: home, background: interrupted)
        XCTAssertNil(report.unexplained)
        XCTAssertEqual(report.gaps.map(\.id), [.worktrees])
        try sample(home, 3, 92)
        XCTAssertTrue(try XCTUnwrap(helper.status?.diskHistory().first).managedChanges.isEmpty)
        var next = try XCTUnwrap(helper.inbox())
        try next.setMeasurement(.worktrees, enabled: false, home: home, ignoring: .init())
        try helper.saveInbox(next, replacing: helper.inbox())
        XCTAssertEqual(try helper.inbox()?.detailedFolders, [])
        XCTAssertFalse(try XCTUnwrap(helper.status?.diskHistory().first).hasManagedReadings)
    }

    func testMultiPassSurveyReopensNestedFoldersAndNeverBackfillsAnEndpoint() throws {
        let home = try prepare()
        let helper = BackgroundProtection(home: home)
        _ = try enable([.downloads, .movies], at: home)
        let nested = home.appending(path: "Downloads/private-child")
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: false)
        let files = (0..<8).map { nested.appending(path: "secret-\($0)") }
        for file in files { try Data(repeating: 6, count: 32_768).write(to: file) }
        func bytes() throws -> Int64 { try files.map { try XCTUnwrap(metadata($0)).st_blocks * 512 }.reduce(0, +) }
        let before = try bytes()
        // Pause just inside the child, then interrupt the next pass before any file checks.
        try sample(home, 0, 140, limit: 1)
        XCTAssertEqual(helper.status?.progress(in: .downloads)?.entries, 1)
        try sample(home, 1, 135, ignored: ["relative"], limit: 4)
        XCTAssertEqual(helper.status?.progress(in: .downloads)?.entries, 1)
        try sample(home, 2, 130, limit: 4)
        XCTAssertEqual(helper.status?.progress(in: .downloads)?.entries, 5)
        XCTAssertEqual(helper.status?.progress(in: .downloads)?.started, start)
        XCTAssertNil(helper.status?.recentSurvey(in: .downloads))
        XCTAssertNil(helper.status?.repeatedGaps)
        let file = SupportFile(home: home, filename: "BackgroundProtection.json")
        let json = String(decoding: try XCTUnwrap(file.read().data), as: UTF8.self)
        for name in [home.path, "private-child", "secret-"] { XCTAssertFalse(json.contains(name)) }
        try sample(home, 3, 125, limit: 4)
        XCTAssertNil(helper.status?.progress(in: .downloads))
        let first = try XCTUnwrap(helper.status?.recentSurvey(in: .downloads))
        XCTAssertEqual(first.bytes, before)
        XCTAssertEqual(first.started, start)
        XCTAssertEqual(first.ended, start + 2700)
        XCTAssertNil(first.change)
        try Data(repeating: 9, count: 131_072).write(to: files[0])
        for i in 4...6 { try sample(home, i, 125 - Int64(i), limit: 3) }
        let status = try XCTUnwrap(helper.status)
        XCTAssertEqual(status.recentSurvey(in: .downloads)?.change, try bytes() - before)
        XCTAssertEqual(status.measuredFolders, [.movies])
        XCTAssertNil(status.lastMeasurement(.downloads))
        XCTAssertEqual(status.folderIssues?[.downloads], .multiPass)
        let drop = try XCTUnwrap(status.diskHistory().first)
        let report = StorageTimeline.Breakdown(drop.event, history: .init(), watching: [], excluding: [], home: home, background: drop)
        XCTAssertNil(report.unexplained)
        XCTAssertTrue(report.gaps.contains { $0.id == .downloads })
        XCTAssertFalse(report.rows.contains { $0.id == .downloads })
        try helper.prepareForApp(now: start + 604_800)
        XCTAssertNil(helper.status?.recentSurvey(in: .downloads)?.change)
        XCTAssertEqual(helper.status?.recentSurvey(in: .downloads)?.bytes, try bytes())
        try helper.clearDiskHistory()
        XCTAssertNil(helper.status?.recentSurvey(in: .downloads))
    }

    func testSurveyRejectsChangedChainAndDiscardsProgressOnRuleDiskConsentAndVersionChanges() throws {
        let home = try prepare()
        let helper = BackgroundProtection(home: home)
        var inbox = try enable([.downloads], at: home)
        let root = TrackedFolder.downloads.location(in: home)
        for i in 0..<6 { try Data([4]).write(to: root.appending(path: "item-\(i)")) }
        try sample(home, 0, 100, limit: 2)
        let file = SupportFile(home: home, filename: "BackgroundProtection.json")
        let saved = try file.read()
        var old = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(saved.data)) as? [String: Any])
        old["revision"] = 9
        _ = try file.write(JSONSerialization.data(withJSONObject: old), replacing: saved.stamp)
        XCTAssertThrowsError(try helper.prepareForApp()) { XCTAssertTrue($0 is BackgroundProtection.ProtocolError) }
        _ = try file.write(try XCTUnwrap(saved.data), replacing: file.read().stamp)
        let other = [home.appending(path: "unrelated").path]
        try sample(home, 1, 100, ignored: other, limit: 2)
        XCTAssertEqual(helper.status?.progress(in: .downloads)?.entries, 2)
        let disk = UUID()
        try sample(home, 2, 100, disk: disk, ignored: other, limit: 2)
        XCTAssertEqual(helper.status?.progress(in: .downloads)?.started, start + 1800)
        try Data([4]).write(to: root.appending(path: "changed"))
        try sample(home, 3, 100, disk: disk, ignored: other, limit: 2)
        XCTAssertEqual(helper.status?.folderIssues?[.downloads], .changed)
        XCTAssertNil(helper.status?.progress(in: .downloads))
        try sample(home, 4, 100, limit: 2)
        XCTAssertEqual(helper.status?.progress(in: .downloads)?.entries, 2)
        try sample(home, 5, 100, ignored: [root.path], limit: 2)
        XCTAssertNil(helper.status?.progress(in: .downloads))
        XCTAssertEqual(helper.status?.folderIssues?[.downloads], .excluded)
        try sample(home, 6, 100, limit: 2)
        XCTAssertNotNil(helper.status?.progress(in: .downloads))
        try inbox.setMeasurement(.downloads, enabled: false, home: home, ignoring: .init())
        try helper.saveInbox(inbox, replacing: helper.inbox())
        XCTAssertNil(helper.status?.progress(in: .downloads))
        XCTAssertFalse(String(decoding: try XCTUnwrap(file.read().data), as: UTF8.self).contains("surveys"))
    }

    func testPrefixTimeoutPreservesCheckpointButMismatchedNamesInvalidateIt() throws {
        let home = try prepare()
        let inbox = try enable([.downloads], at: home)
        let root = TrackedFolder.downloads.location(in: home)
        for i in 0..<7 { try Data([4]).write(to: root.appending(path: "item-\(i)")) }
        let rules = Data(repeating: 3, count: 32)
        func attempt(_ prior: FolderSurvey?, _ step: Int, budget: Duration = .seconds(4),
                     expecting issue: SpaceInventory.CoverageIssue) -> FolderSurvey {
            let date = start + Double(step * 900)
            let pass = FolderSurvey.Pass(prior, rules: rules, now: date)
            XCTAssertThrowsError(try inbox.sampleFolder(.downloads, home: home, ignoring: .init(), sample: date,
                                                       started: .now, entryLimit: 3, budget: budget, pass: pass)) {
                XCTAssertEqual($0 as? SpaceInventory.CoverageIssue, issue)
            }
            return pass.survey
        }
        let first = attempt(nil, 0, expecting: .entryLimit)
        let timeout = attempt(first, 1, budget: .zero, expecting: .timeLimit)
        XCTAssertEqual(timeout.batch?.entries, 3)
        var next = attempt(timeout, 2, expecting: .entryLimit)
        let saved = try XCTUnwrap(next.batch)
        XCTAssertEqual(saved.entries, 6)
        let frame = try XCTUnwrap(saved.positions.first)
        next.batch = .init(started: saved.started, entries: saved.entries, bytes: saved.bytes, linked: false,
                           positions: [.init(directory: frame.directory, moved: false, count: frame.count,
                                             prefix: Data(repeating: 0, count: 32))])
        let rejected = attempt(next, 3, expecting: .changed)
        XCTAssertNil(rejected.batch)
        XCTAssertNil(rejected.latest)
    }

    func testSplitResourceNeverBecomesACompleteCurrentPassComparison() throws {
        let home = try prepare()
        let helper = BackgroundProtection(home: home)
        var inbox = try enable([.runs], at: home)
        try inbox.setResourceTracking(.runs, enabled: true)
        try helper.saveInbox(inbox, replacing: helper.inbox())
        let root = TrackedFolder.runs.location(in: home).appending(path: "private-run")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        for i in 0..<3 { try Data([1]).write(to: root.appending(path: "file-\(i)")) }
        try sample(home, 0, 110)
        try sample(home, 1, 100, limit: 2)
        try sample(home, 2, 90, limit: 2)
        XCTAssertEqual(helper.status?.folderIssues?[.runs], .multiPass)
        let drop = try XCTUnwrap(helper.status?.diskHistory().first)
        XCTAssertTrue(drop.managedPartial)
        XCTAssertTrue(drop.managedChanges.isEmpty)
        try FileManager.default.createSymbolicLink(at: root.appending(path: "link"), withDestinationURL: home)
        for i in 3...5 { try sample(home, i, 90, limit: 2) }
        XCTAssertEqual(helper.status?.folderIssues?[.runs], .unsupported)
        XCTAssertNil(helper.status?.recentSurvey(in: .runs))
        XCTAssertNil(helper.status?.progress(in: .runs))
    }

    func testSteadyGrowthWarnsNearReserveWithoutRapidDropAndResetsAcrossSleep() throws {
        let home = try prepare()
        let helper = BackgroundProtection(home: home)
        try sample(home, 0, 66, uptime: 0)
        try sample(home, 1, 65, uptime: 900)
        XCTAssertEqual(helper.status?.disk?.warning, false)
        try sample(home, 2, 64, uptime: 1800)
        let status = try XCTUnwrap(helper.status)
        XCTAssertEqual(status.disk?.reserveMinutes, 60)
        XCTAssertEqual(status.disk?.warning, true)
        let drop = try XCTUnwrap(status.diskHistory().first)
        XCTAssertFalse(drop.event.rapid)
        XCTAssertEqual(drop.reserveMinutes, 60)
        let reserve = StorageReserve(60, binary: true)
        func goal(_ free: Int64, on id: UUID) -> CleanupGoal? {
            reserve.recoveryGoal(at: .init(available: free * gib, total: 500 * gib), volume: id, background: drop)
        }
        XCTAssertEqual(goal(64, on: volume)?.targetFree, drop.event.start.free)
        XCTAssertEqual(goal(59, on: volume)?.targetFree, reserve.bytes)
        XCTAssertNil(goal(59, on: UUID()))
        XCTAssertNil(goal(70, on: volume))
        XCTAssertEqual(try helper.inbox()?.entries.first { $0.kind == .backgroundLoss }?.date, drop.warningDate)
        try sample(home, 3, 63, uptime: 1900)
        XCTAssertNil(helper.status?.disk?.warning)
        try sample(home, 4, 62, uptime: 2800)
        XCTAssertEqual(helper.status?.disk?.warning, false)
        try sample(home, 5, 61, reserve: 50, uptime: 3700)
        XCTAssertNil(helper.status?.disk?.warning)
    }

    func testSmallGrowingResourceOutranksLargeStableOnesThroughLaterLowAndArchival() throws {
        let home = try prepare()
        let helper = BackgroundProtection(home: home)
        var box = try enable([.runs], at: home)
        try box.setResourceTracking(.runs, enabled: true)
        try helper.saveInbox(box, replacing: helper.inbox())
        let root = TrackedFolder.runs.location(in: home)
        for i in 0...40 {
            let dir = root.appending(path: "private-name-\(i)")
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
            if i < 40 { try Data(repeating: 8, count: 131_072).write(to: dir.appending(path: "item")) }
        }
        try sample(home, 0, 120)
        try sample(home, 1, 110)
        let item = root.appending(path: "private-name-40/small")
        try Data(repeating: 5, count: 32_768).write(to: item)
        try sample(home, 2, 100)
        let drop = try XCTUnwrap(helper.status?.diskHistory().first)
        let row = try XCTUnwrap(drop.managedChanges.first)
        XCTAssertGreaterThan(row.change, 0)
        XCTAssertEqual(try helper.resourceNames(for: drop.id, ignoring: .init())[row.id], "private-name-40")
        try sample(home, 3, 120)
        try sample(home, 4, 110)
        let saved = try XCTUnwrap(helper.status?.diskHistory().last)
        XCTAssertTrue(saved.managedPartial)
        XCTAssertEqual(saved.managedChanges.first?.id, row.id)
        XCTAssertTrue(try XCTUnwrap(saved.resources).allSatisfy { $0.entries.count <= 32 })
        XCTAssertFalse(String(decoding: try JSONEncoder().encode(saved), as: UTF8.self).contains("private-name"))
    }

    func testRevisionFiveUpgradePreservesHistoryWithoutAddingManagedConsent() throws {
        let home = try prepare()
        let helper = BackgroundProtection(home: home)
        _ = try enable([.docker], at: home)
        try sample(home, 0, 100)
        try sample(home, 1, 80)
        let prior = try XCTUnwrap(helper.inbox())
        let file = SupportFile(home: home, filename: "BackgroundProtection.json")
        let saved = try file.read()
        var envelope = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(saved.data)) as? [String: Any])
        var state = try XCTUnwrap(envelope["state"] as? [String: Any])
        var status = try XCTUnwrap(state["status"] as? [String: Any])
        status["writerRevision"] = 5
        state["status"] = status
        envelope["state"] = state
        envelope["revision"] = 5
        _ = try file.write(JSONSerialization.data(withJSONObject: envelope), replacing: saved.stamp)
        try helper.prepareForApp()
        XCTAssertFalse(try XCTUnwrap(helper.status).compatible)
        XCTAssertEqual(try helper.inbox(), prior)
        XCTAssertTrue(prior.detailedFolders.isEmpty)
        XCTAssertEqual(helper.status?.lastMeasurement(.docker), start + 900)
        XCTAssertEqual(helper.status?.diskHistory().first?.event.loss, 20 * gib)
        try sample(home, 2, 60)
        XCTAssertTrue(try XCTUnwrap(helper.status).compatible)
        XCTAssertFalse(try XCTUnwrap(helper.status?.diskHistory().first).hasManagedReadings)
        var consent = try XCTUnwrap(helper.inbox())
        try consent.setResourceTracking(.docker, enabled: true)
        try helper.saveInbox(consent, replacing: helper.inbox())
        let current = try file.read()
        var invalid = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(current.data)) as? [String: Any])
        invalid["revision"] = 5
        _ = try file.write(JSONSerialization.data(withJSONObject: invalid), replacing: current.stamp)
        XCTAssertThrowsError(try helper.prepareForApp()) { XCTAssertTrue($0 is BackgroundProtection.ProtocolError) }
    }

    func testFolderEvidenceFollowsLowestSampleAndOriginalAlertWithoutSavingPaths() throws {
        let home = try prepare()
        let helper = BackgroundProtection(home: home)
        try sample(home, 0, 105)
        XCTAssertEqual(helper.status?.measuredFolders, [])
        _ = try enable([.runs, .downloads], at: home)
        try sample(home, 1, 105)
        let vm = TrackedFolder.runs.location(in: home).appending(path: "private-fixture.dmg")
        let other = TrackedFolder.downloads.location(in: home).appending(path: "private-file")
        try Data(repeating: 29, count: 65_536).write(to: vm)
        try Data(repeating: 37, count: 4096).write(to: other)
        try sample(home, 2, 85)
        let alert = try XCTUnwrap(helper.inbox()?.entries.first { $0.kind == .backgroundLoss })
        try Data(repeating: 29, count: 262_144).write(to: vm)
        try sample(home, 3, 52)
        try sample(home, 4, 57)
        let drop = try XCTUnwrap(helper.status?.diskHistory().first { $0.warningDate == alert.date })
        let report = StorageTimeline.Breakdown(drop.event, history: .init(), watching: [],
                                               excluding: [], home: home, background: drop)
        let allocated = try XCTUnwrap(metadata(vm)).st_blocks * 512
        let total = allocated + (try XCTUnwrap(metadata(other))).st_blocks * 512
        XCTAssertEqual(report.rows.map(\.id), [.runs, .downloads])
        XCTAssertEqual(report.rows.first?.change, allocated)
        XCTAssertEqual(report.net, total)
        XCTAssertEqual(report.unexplained, 53 * gib - total)
        XCTAssertEqual(drop.event.last.free, 57 * gib)
        let path = SupportFile(home: home, filename: "BackgroundProtection.json")
        let json = String(decoding: try XCTUnwrap(path.read().data), as: UTF8.self)
        for value in [home.path, vm.lastPathComponent, other.lastPathComponent, volume.uuidString] {
            XCTAssertFalse(json.contains(value))
        }
        XCTAssertEqual(try Data(contentsOf: vm).count, 262_144)
        var next = try XCTUnwrap(helper.inbox())
        try next.setMeasurement(.runs, enabled: false, home: home, ignoring: .init())
        try helper.saveInbox(next, replacing: helper.inbox())
        XCTAssertEqual(helper.status?.diskHistory().first?.measuredFolders, [.downloads])
        try helper.clearDiskHistory()
        XCTAssertEqual(helper.status?.measuredFolders, [])
        XCTAssertTrue(try XCTUnwrap(helper.status).diskHistory().isEmpty)
        XCTAssertEqual(try helper.inbox()?.measuredFolders, [.downloads])
        try helper.setMode(.off)
        XCTAssertEqual(try helper.inbox()?.measuredFolders, [])
    }

    func testFolderCoverageRejectsReplacementExclusionsAndOverBudgetTotals() throws {
        let home = try prepare()
        let helper = BackgroundProtection(home: home)
        var box = try enable([.downloads, .movies, .worktrees], at: home)
        XCTAssertThrowsError(try box.setMeasurement(.custom("Private"), enabled: true, home: home, ignoring: .init()))
        XCTAssertThrowsError(try box.setMeasurement(.xcode, enabled: true, home: home, ignoring: .init()))
        let root = TrackedFolder.worktrees.location(in: home)
        try Data([1]).write(to: root.appending(path: "one"))
        try Data([2]).write(to: root.appending(path: "two"))
        XCTAssertThrowsError(try box.sampleFolder(.worktrees, home: home, ignoring: .init(), sample: start,
                                                 started: .now, entryLimit: 1)) {
            XCTAssertEqual($0 as? SpaceInventory.CoverageIssue, .entryLimit)
        }
        XCTAssertThrowsError(try box.sampleFolder(.worktrees, home: home, ignoring: .init(), sample: start,
                                                 started: .now, budget: .zero)) {
            XCTAssertEqual($0 as? SpaceInventory.CoverageIssue, .timeLimit)
        }
        XCTAssertThrowsError(try box.sampleFolder(.worktrees, home: home, ignoring: .init(), sample: start,
                                                 started: .now - 21)) {
            XCTAssertEqual($0 as? SpaceInventory.CoverageIssue, .unaligned)
        }
        try sample(home, 0, 99)
        let downloads = TrackedFolder.downloads.location(in: home)
        try FileManager.default.moveItem(at: downloads, to: home.appending(path: "old"))
        try FileManager.default.createDirectory(at: downloads, withIntermediateDirectories: true)
        try sample(home, 1, 83, ignored: [root.path])
        XCTAssertEqual(helper.status?.measuredFolders, [.movies])
        XCTAssertEqual(helper.status?.folderIssues, [.downloads: .replaced, .worktrees: .excluded])
        XCTAssertEqual(helper.status?.lastMeasurement(.downloads), start)
        XCTAssertEqual(helper.status?.lastMeasurement(.movies), start + 900)
        XCTAssertThrowsError(try box.testCoverage(.downloads, home: home, ignoring: .init())) {
            XCTAssertEqual($0 as? SpaceInventory.CoverageIssue, .replaced)
        }
        XCTAssertEqual(helper.status?.incomplete, true)
        let drop = try XCTUnwrap(helper.status?.diskHistory().first)
        let report = StorageTimeline.Breakdown(drop.event, history: .init(), watching: [],
                                               excluding: [], home: home, background: drop)
        XCTAssertEqual(report.rows.map(\.id), [.movies])
        XCTAssertEqual(Set(report.gaps.map(\.id)), [.downloads, .worktrees])
        XCTAssertNil(report.unexplained)
        XCTAssertTrue(report.gaps.contains { $0.id == .downloads && $0.reason.contains("replaced") })
        XCTAssertTrue(report.gaps.contains { $0.id == .worktrees && $0.reason.contains("Excluded") })
        try helper.prepareForApp(now: start + 604_800 + 900)
        XCTAssertNil(helper.status?.folderIssues)
        XCTAssertNil(helper.status?.lastMeasurement(.downloads))
        XCTAssertEqual(helper.status?.measuredFolders, [])
        XCTAssertNil(helper.status?.oldestLoss)
    }

    func testCoverageTestIsReadOnlyWithoutHelperAndNeverUsesAnUnapprovedFolder() throws {
        let home = try fixture()
        let box = AlertInbox()
        let root = TrackedFolder.downloads.location(in: home)
        XCTAssertThrowsError(try box.testCoverage(.downloads, home: home, ignoring: .init())) {
            XCTAssertEqual($0 as? SpaceInventory.CoverageIssue, .missing)
        }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let item = root.appending(path: "private-file")
        try Data(repeating: 2, count: 8192).write(to: item)
        let reading = try box.testCoverage(.downloads, home: home, ignoring: .init())
        XCTAssertEqual(reading, try XCTUnwrap(metadata(item)).st_blocks * 512)
        let child = root.appending(path: "Smaller")
        try FileManager.default.createDirectory(at: child, withIntermediateDirectories: false)
        XCTAssertEqual(try box.testCoverage(.downloads, home: home, ignoring: .init(), subfolder: child), 0)
        XCTAssertThrowsError(try box.testCoverage(.downloads, home: home, ignoring: .init(), subfolder: home))
        XCTAssertThrowsError(try box.testCoverage(.downloads, home: home, ignoring: .init(paths: [child.path]), subfolder: child))
        let link = root.appending(path: "Alias")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: child)
        XCTAssertThrowsError(try box.testCoverage(.downloads, home: home, ignoring: .init(), subfolder: link))
        XCTAssertThrowsError(try box.testCoverage(.downloads, home: home, ignoring: .init(paths: [item.path])))
        XCTAssertThrowsError(try box.testCoverage(.custom("Private"), home: home, ignoring: .init()))
        XCTAssertThrowsError(try box.sampleFolder(.downloads, home: home, ignoring: .init(), sample: start, started: .now))
        XCTAssertEqual(box, AlertInbox())
        XCTAssertFalse(FileManager.default.fileExists(atPath: home.appending(path: "Library/Application Support/DiskCove/BackgroundProtection.json").path))
    }

    func testCoverageRecoveryKeepsHistoricalGapAndClearsDiagnosticsWithConsent() throws {
        let home = try prepare()
        let helper = BackgroundProtection(home: home)
        _ = try enable([.downloads, .movies], at: home)
        let downloads = TrackedFolder.downloads.location(in: home)
        try sample(home, 0, 100, ignored: [downloads.path])
        try sample(home, 1, 77)
        let drop = try XCTUnwrap(helper.status?.diskHistory().first)
        let report = StorageTimeline.Breakdown(drop.event, history: .init(), watching: [], excluding: [], home: home, background: drop)
        XCTAssertTrue(report.gaps.contains { $0.id == .downloads && $0.reason.contains("Start") })
        XCTAssertNil(report.unexplained)
        XCTAssertEqual(helper.status?.lastMeasurement(.downloads), start + 900)
        XCTAssertEqual(helper.status?.folderIssues, [:])
        try sample(home, 2, 77, ignored: [downloads.path])
        let saved = try XCTUnwrap(helper.inbox())
        _ = try saved.testCoverage(.downloads, home: home, ignoring: .init())
        XCTAssertEqual(helper.status?.folderIssues?[.downloads], .excluded)
        XCTAssertEqual(helper.status?.lastMeasurement(.downloads), start + 900)
        var box = saved
        try box.setMeasurement(.downloads, enabled: false, home: home, ignoring: .init())
        try helper.saveInbox(box, replacing: saved)
        XCTAssertNil(helper.status?.folderIssues?[.downloads])
        XCTAssertNil(helper.status?.lastMeasurement(.downloads))
        XCTAssertEqual(helper.status?.lastMeasurement(.movies), start + 1800)
        try helper.clearDiskHistory()
        XCTAssertNil(helper.status?.lastMeasurement(.movies))
        XCTAssertNil(helper.status?.folderIssues)
    }

    func testSmallerScopeRequiresRecentCompleteTestConsentAndCurrentIdentity() throws {
        let home = try prepare()
        let helper = BackgroundProtection(home: home)
        let original = try enable([.downloads], at: home)
        let child = home.appending(path: "Downloads/Smaller", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: child, withIntermediateDirectories: false)
        let probe = try original.checkCoverage(.downloads, home: home, ignoring: .init(), subfolder: child)
        XCTAssertEqual(probe.folder, .custom("Downloads/Smaller"))
        var box = original
        try box.monitor(probe, home: home, ignoring: .init(), confirmed: false, approved: true)
        XCTAssertThrowsError(try box.setMeasurement(probe.folder, enabled: true, home: home, ignoring: .init()))
        XCTAssertThrowsError(try box.monitor(probe, home: home, ignoring: .init(), confirmed: true, approved: false))
        for date in [Date.now + 301, Date.now - 60] {
            XCTAssertThrowsError(try box.monitor(probe, home: home, ignoring: .init(), confirmed: true,
                                                 approved: true, now: date))
        }
        XCTAssertThrowsError(try box.monitor(probe, home: home, ignoring: .init(paths: [child.path]),
                                             confirmed: true, approved: true))
        try FileManager.default.moveItem(at: child, to: home.appending(path: "original"))
        try FileManager.default.createDirectory(at: child, withIntermediateDirectories: false)
        XCTAssertThrowsError(try box.monitor(probe, home: home, ignoring: .init(), confirmed: true, approved: true))
        try Data().write(to: child.appending(path: ".harness-run.json"))
        XCTAssertThrowsError(try box.checkCoverage(.downloads, home: home, ignoring: .init(), subfolder: child))
        XCTAssertEqual(box, original)
        XCTAssertEqual(try helper.inbox(), original)
    }

    func testReplacingScopeForgetsOnlyItsEvidenceAndUsesFreshReserveAlertReadings() throws {
        let home = try prepare()
        let helper = BackgroundProtection(home: home)
        let file = SupportFile(home: home, filename: "BackgroundProtection.json")
        _ = try enable([.downloads, .movies, .runs], at: home)
        let child = home.appending(path: "Downloads/SelectedScope", directoryHint: .isDirectory)
        func replaceScope(_ url: URL) throws -> TrackedFolder {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
            let current = try XCTUnwrap(helper.inbox())
            let probe = try current.checkCoverage(.downloads, home: home, ignoring: .init(), subfolder: url)
            var next = current
            try next.monitor(probe, home: home, ignoring: .init(), confirmed: true, approved: true)
            try helper.saveInbox(next, replacing: current)
            return probe.folder
        }
        try sample(home, 0, 100)
        try sample(home, 1, 85)
        let folder = try replaceScope(child)
        XCTAssertEqual(try helper.inbox()?.measuredFolders, [folder, .movies, .runs])
        XCTAssertEqual(helper.status?.diskHistory().first?.measuredFolders, [.movies, .runs])
        XCTAssertEqual(helper.status?.measuredFolders, [.movies, .runs])
        XCTAssertNil(helper.status?.lastMeasurement(.downloads))
        XCTAssertNil(helper.status?.lastMeasurement(folder))
        try sample(home, 2, 105, approved: true)
        let item = child.appending(path: "private-test-name")
        try Data(repeating: 3, count: 8192).write(to: item)
        try Data(repeating: 9, count: 65_536).write(to: home.appending(path: "Downloads/ignored-sibling"))
        try sample(home, 3, 53, approved: true)
        let drop = try XCTUnwrap(helper.status?.diskHistory().first)
        XCTAssertEqual(helper.status?.lowSpace, true)
        XCTAssertEqual(try helper.inbox()?.entries.first { $0.kind == .backgroundLoss }?.date, drop.warningDate)
        let report = StorageTimeline.Breakdown(drop.event, history: .init(), watching: [], excluding: [],
                                               home: home, background: drop)
        let allocated = try XCTUnwrap(metadata(item)).st_blocks * 512
        XCTAssertEqual(report.rows.first { $0.id == folder }?.change, allocated)
        XCTAssertEqual(report.net, allocated)
        XCTAssertEqual(report.unexplained, 52 * gib - allocated)
        let saved = String(decoding: try XCTUnwrap(file.read().data), as: UTF8.self)
        XCTAssertFalse(saved.contains(item.lastPathComponent))
        XCTAssertFalse(saved.contains(home.lastPathComponent))
        let other = try replaceScope(home.appending(path: "Downloads/OtherScope", directoryHint: .isDirectory))
        XCTAssertEqual(try helper.inbox()?.measurement(in: .downloads), other)
        XCTAssertEqual(helper.status?.lastMeasurement(.movies), start + 2700)
        XCTAssertNil(helper.status?.lastMeasurement(other))
        XCTAssertFalse(String(decoding: try XCTUnwrap(file.read().data), as: UTF8.self).contains("SelectedScope"))
        try helper.setMode(.off)
        XCTAssertFalse(String(decoding: try XCTUnwrap(file.read().data), as: UTF8.self).contains("OtherScope"))
    }

    func testRepeatedGapsPreserveLastCompleteAndDetectReplacedParent() throws {
        let home = try prepare()
        let helper = BackgroundProtection(home: home)
        let movies = TrackedFolder.movies.location(in: home)
        let child = movies.appending(path: "Selected", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: child, withIntermediateDirectories: true)
        var box = try XCTUnwrap(helper.inbox())
        let probe = try box.checkCoverage(.movies, home: home, ignoring: .init(), subfolder: child)
        try box.monitor(probe, home: home, ignoring: .init(), confirmed: true, approved: true)
        XCTAssertThrowsError(try box.setMeasurement(.movies, enabled: true, home: home, ignoring: .init()))
        try helper.saveInbox(box, replacing: helper.inbox())
        try sample(home, 0, 100, approved: true)
        try sample(home, 1, 99)
        XCTAssertEqual(helper.status?.folderIssues?[probe.folder], .approval)
        try sample(home, 2, 98, ignored: [child.path], approved: true)
        XCTAssertNil(helper.status?.repeatedGaps)
        try sample(home, 3, 97, ignored: [child.path], approved: true)
        XCTAssertEqual(helper.status?.folderIssues?[probe.folder], .excluded)
        XCTAssertEqual(helper.status?.repeatedGaps, [probe.folder])
        XCTAssertEqual(helper.status?.lastMeasurement(probe.folder), start)
        XCTAssertEqual(helper.status?.measuredFolders, [])
        try sample(home, 4, 80, approved: true)
        XCTAssertNil(helper.status?.repeatedGaps)
        XCTAssertEqual(helper.status?.lastMeasurement(probe.folder), start + 3600)
        let drop = try XCTUnwrap(helper.status?.diskHistory().first)
        let report = StorageTimeline.Breakdown(drop.event, history: .init(), watching: [], excluding: [],
                                               home: home, background: drop)
        XCTAssertNil(report.unexplained)
        XCTAssertEqual(report.gaps.map(\.id), [probe.folder])
        let original = home.appending(path: "original", directoryHint: .isDirectory)
        try FileManager.default.moveItem(at: movies, to: original)
        try FileManager.default.createDirectory(at: movies, withIntermediateDirectories: false)
        try FileManager.default.moveItem(at: original.appending(path: "Selected"), to: child)
        try sample(home, 5, 80, approved: true)
        XCTAssertEqual(helper.status?.folderIssues?[probe.folder], .replaced)
        XCTAssertEqual(helper.status?.measuredFolders, [])
    }

    func testUptimeDiscontinuityDiscardsComparisonAndStartsNewBaseline() throws {
        let home = try prepare()
        let helper = BackgroundProtection(home: home)
        _ = try enable([.downloads], at: home)
        try sample(home, 0, 100, uptime: 4000)
        try sample(home, 1, 60, uptime: 4100)
        XCTAssertNil(helper.status?.disk?.warning)
        XCTAssertEqual(helper.status?.diskHistory().count, 0)
        try sample(home, 2, 50, uptime: 5000)
        XCTAssertEqual(helper.status?.diskHistory().first?.event.start.free, 60 * gib)
        try sample(home, 3, 40, uptime: 80)
        XCTAssertEqual(helper.status?.diskHistory().first?.event.status, .interrupted)
    }

    func testSeparateConsentClearAndFreshBaseline() throws {
        let home = try prepare(history: false)
        let helper = BackgroundProtection(home: home)
        try sample(home, 0, 100)
        try sample(home, 1, 95)
        XCTAssertEqual(helper.status?.disk?.warning, true)
        XCTAssertEqual(helper.status?.diskHistory().count, 0)
        var inbox = try XCTUnwrap(helper.inbox())
        inbox.keepDiskHistory = true
        try helper.saveInbox(inbox, replacing: helper.inbox())
        try sample(home, 2, 90)
        XCTAssertEqual(helper.status?.diskHistory().count, 0)
        try sample(home, 3, 86)
        XCTAssertEqual(helper.status?.diskHistory().first?.event.start.free, 90 * gib)
        let original = try helper.inbox()
        try helper.clearDiskHistory()
        XCTAssertEqual(try helper.inbox(), original)
        XCTAssertEqual(helper.status?.disk?.warning, true)
        try sample(home, 4, 81)
        XCTAssertEqual(helper.status?.diskHistory().count, 0)
        try sample(home, 5, 78)
        XCTAssertEqual(helper.status?.diskHistory().first?.event.start.free, 81 * gib)
        inbox = try XCTUnwrap(helper.inbox())
        inbox.warnOnDiskLoss = false
        try helper.saveInbox(inbox, replacing: helper.inbox())
        XCTAssertFalse(inbox.keepDiskHistory)
        XCTAssertNil(helper.status?.oldestLoss)
        inbox.keepDiskHistory = true
        XCTAssertThrowsError(try helper.saveInbox(inbox, replacing: helper.inbox()))
    }

    func testOriginalAlertSurvivesFlatReadingsWithMeasuredLowAndCurrentReserve() throws {
        let home = try prepare()
        let helper = BackgroundProtection(home: home)
        for (step, free) in [Int64(95), 75, 45, 45, 52].enumerated() { try sample(home, step, free) }
        let alert = try XCTUnwrap(helper.inbox()?.entries.first { $0.kind == .backgroundLoss })
        XCTAssertFalse(alert.active)
        XCTAssertEqual(helper.status?.disk?.drop, 0)
        let drop = try XCTUnwrap(helper.status?.diskHistory().first { $0.warningDate == alert.date })
        XCTAssertEqual(drop.event.loss, 50 * gib)
        XCTAssertEqual(drop.event.low.date, start + 1800)
        XCTAssertEqual(drop.event.last.free, 52 * gib)
        let point = try XCTUnwrap(StorageTrend.Point(available: 57 * gib, total: 500 * gib))
        XCTAssertTrue(drop.matches(point, volume: volume))
        XCTAssertFalse(drop.matches(point, volume: UUID()))
        XCTAssertFalse(drop.matches(point, volume: volume, now: point.date + 46))
        XCTAssertEqual(StorageReserve(60, binary: true).shortfall(free: point.free, total: point.total), 3_222_000_000)
        var history = StorageTrend()
        let downloads = TrackedFolder.downloads
        let root = downloads.location(in: home)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let stamp = Stamp(try XCTUnwrap(directoryInfo(root)))
        func report() -> StorageTimeline.Breakdown {
            .init(drop.event, history: history, watching: [downloads], excluding: [], home: home)
        }
        XCTAssertNil(report().unexplained)
        for (date, size) in [(drop.id, gib), (drop.event.low.date, 11 * gib)] {
            let reading = StorageTrend.Measurement(folder: downloads, date: date, bytes: size, root: stamp)
            _ = history.record(nil, watching: [downloads], measured: [reading], now: date,
                               preserving: [drop.id, drop.event.low.date])
        }
        XCTAssertEqual(report().net, 10 * gib)
        XCTAssertEqual(report().unexplained, 40 * gib)
        try sample(home, 5, 97)
        XCTAssertEqual(helper.status?.diskHistory().first?.event.status, .recovered)
        let file = SupportFile(home: home, filename: "BackgroundProtection.json")
        let json = String(decoding: try XCTUnwrap(file.read().data), as: UTF8.self)
        XCTAssertFalse(json.contains(home.path))
        XCTAssertFalse(json.contains(volume.uuidString))
        try helper.prepareForApp(now: start + 604_800)
        XCTAssertNil(helper.status?.oldestLoss)
        XCTAssertTrue(try XCTUnwrap(helper.inbox()).entries.contains(alert))
    }

    func testGapsPauseVolumeAndReserveBoundaries() throws {
        let home = try prepare()
        let helper = BackgroundProtection(home: home)
        try sample(home, 0, 160)
        try sample(home, 1, 100)
        try sample(home, 5, 200)
        XCTAssertEqual(helper.status?.diskHistory().first?.event.status, .interrupted)
        XCTAssertEqual(helper.status?.diskHistory().first?.event.last.free, 100 * gib)
        try sample(home, 6, 190)
        XCTAssertEqual(try helper.inbox()?.entries.first(where: { $0.kind == .backgroundLoss })?.date,
                       helper.status?.diskHistory().first?.warningDate)
        try sample(home, 7, 105, disk: UUID())
        try sample(home, 8, 95)
        try sample(home, 9, 80, reserve: 50)
        XCTAssertEqual(helper.status?.diskHistory().map(\.event.loss), [10 * gib, 60 * gib])
        try sample(home, 10, 60, reserve: 50)
        try helper.setMode(.paused)
        XCTAssertEqual(helper.status?.diskHistory().map(\.event.status), [.interrupted, .interrupted, .interrupted])
        try helper.setMode(.off)
        XCTAssertNil(helper.status?.oldestLoss)
        XCTAssertFalse(try XCTUnwrap(helper.inbox()).keepDiskHistory)
    }

    func testRevisionSixKeepsAlertsAndHistoryWithoutAuthorizingRefresh() throws {
        let home = try prepare()
        let helper = BackgroundProtection(home: home)
        let file = SupportFile(home: home, filename: "BackgroundProtection.json")
        try sample(home, 0, 90)
        try sample(home, 1, 70)
        var box = try XCTUnwrap(helper.inbox())
        box.acknowledge(try XCTUnwrap(box.entries.first))
        try helper.saveInbox(box, replacing: helper.inbox())
        let saved = try file.read()
        var envelope = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(saved.data)) as? [String: Any])
        var state = try XCTUnwrap(envelope["state"] as? [String: Any])
        var status = try XCTUnwrap(state["status"] as? [String: Any])
        status["writerRevision"] = 6
        state["status"] = status
        envelope["state"] = state
        envelope["revision"] = 6
        _ = try file.write(JSONSerialization.data(withJSONObject: envelope), replacing: saved.stamp)
        try helper.prepareForApp(now: start + 2_000)
        XCTAssertNil(helper.signatureRefresh)
        XCTAssertEqual(helper.status?.compatible, false)
        XCTAssertEqual(helper.status?.diskHistory(at: start + 2_000).first?.event.loss, 20 * gib)
        XCTAssertEqual(try helper.inbox(), box)
        state["refresh"] = ["failures": 0]
        envelope["state"] = state
        _ = try file.write(JSONSerialization.data(withJSONObject: envelope), replacing: file.read().stamp)
        XCTAssertThrowsError(try helper.prepareForApp())
        XCTAssertEqual(helper.mode, .off)
    }

    func testRevisionEightKeepsPresetConsentAndAlertsButCannotGrantCustomScopes() throws {
        let home = try prepare()
        let helper = BackgroundProtection(home: home)
        _ = try enable([.downloads], at: home)
        try sample(home, 0, 100)
        try sample(home, 1, 75)
        let inbox = try XCTUnwrap(helper.inbox())
        let file = SupportFile(home: home, filename: "BackgroundProtection.json")
        func simulateOldWriter() throws {
            let current = try file.read()
            var record = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(current.data)) as? [String: Any])
            var state = try XCTUnwrap(record["state"] as? [String: Any])
            var status = try XCTUnwrap(state["status"] as? [String: Any])
            status["writerRevision"] = 8
            state["status"] = status
            record["state"] = state
            record["revision"] = 8
            _ = try file.write(JSONSerialization.data(withJSONObject: record), replacing: current.stamp)
        }
        try simulateOldWriter()
        try helper.prepareForApp(now: start + 910)
        XCTAssertEqual(try helper.inbox(), inbox)
        XCTAssertEqual(helper.status?.compatible, false)
        XCTAssertEqual(helper.status?.diskHistory().first?.measuredFolders, [.downloads])
        let child = home.appending(path: "Downloads/Smaller", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: child, withIntermediateDirectories: false)
        var box = inbox
        let probe = try box.checkCoverage(.downloads, home: home, ignoring: .init(), subfolder: child)
        try box.monitor(probe, home: home, ignoring: .init(), confirmed: true, approved: true)
        try helper.saveInbox(box, replacing: inbox)
        try simulateOldWriter()
        XCTAssertThrowsError(try helper.prepareForApp()) { XCTAssertTrue($0 is BackgroundProtection.ProtocolError) }
        XCTAssertEqual(helper.mode, .off)
    }

    func testRevisionSevenRetainsPriorOptInsWithoutEnablingLaunchChecks() throws {
        let home = try prepare()
        let helper = BackgroundProtection(home: home)
        try helper.setSignatureRefresh(true)
        try sample(home, 0, 90)
        let inbox = try helper.inbox()
        let file = SupportFile(home: home, filename: "BackgroundProtection.json")
        let current = try file.read()
        var prior = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(current.data)) as? [String: Any])
        var previousState = try XCTUnwrap(prior["state"] as? [String: Any])
        var previousStatus = try XCTUnwrap(previousState["status"] as? [String: Any])
        previousStatus["writerRevision"] = 7
        previousState["status"] = previousStatus
        prior["state"] = previousState
        prior["revision"] = 7
        _ = try file.write(JSONSerialization.data(withJSONObject: prior), replacing: current.stamp)
        try helper.prepareForApp(now: start + 10)
        XCTAssertEqual(helper.mode, .enabled)
        XCTAssertNotNil(helper.signatureRefresh)
        XCTAssertEqual(helper.status?.compatible, false)
        XCTAssertEqual(try helper.inbox(), inbox)
        XCTAssertNil(try helper.startupMonitor())
        try helper.setStartupMonitoring(true)
        let migrated = try file.read()
        var stale = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(migrated.data)) as? [String: Any])
        stale["revision"] = 7
        _ = try file.write(JSONSerialization.data(withJSONObject: stale), replacing: migrated.stamp)
        XCTAssertThrowsError(try helper.prepareForApp())
        XCTAssertEqual(helper.mode, .off)
    }

    func testBoundedHistoryAndUpgradeFromPriorEnvelope() throws {
        let home = try prepare(history: false)
        let helper = BackgroundProtection(home: home)
        let file = SupportFile(home: home, filename: "BackgroundProtection.json")
        try sample(home, 0, 90)
        try sample(home, 1, 80)
        var box = try XCTUnwrap(helper.inbox())
        box.acknowledge(try XCTUnwrap(box.entries.first))
        try helper.saveInbox(box, replacing: helper.inbox())
        let current = try file.read()
        var record = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(current.data)) as? [String: Any])
        record["revision"] = 2
        _ = try file.write(JSONSerialization.data(withJSONObject: record), replacing: current.stamp)
        try helper.prepareForApp()
        XCTAssertEqual(try helper.inbox(), box)
        let next = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(file.read().data)) as? [String: Any])
        XCTAssertEqual(next["revision"] as? Int, 12)
        box.keepDiskHistory = true
        try helper.saveInbox(box, replacing: helper.inbox())
        for step in 2...69 { try sample(home, step, step.isMultiple(of: 2) ? 90 : 80) }
        let history = try XCTUnwrap(helper.status?.diskHistory())
        XCTAssertEqual(history.count, 32)
        XCTAssertEqual(history.last?.id, start + 6 * 900)
        XCTAssertEqual(history.first?.warningDate, start + 69 * 900)
    }

    func testUpgradePreservesV4BaselineAndEarlierDropWithoutInventingDiagnostics() throws {
        let home = try prepare()
        let helper = BackgroundProtection(home: home)
        _ = try enable([.downloads], at: home)
        try sample(home, 0, 90)
        try sample(home, 1, 70)
        let savedInbox = try helper.inbox()
        let file = SupportFile(home: home, filename: "BackgroundProtection.json")
        let saved = try file.read()
        var envelope = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(saved.data)) as? [String: Any])
        var state = try XCTUnwrap(envelope["state"] as? [String: Any])
        var status = try XCTUnwrap(state["status"] as? [String: Any])
        var drops = try XCTUnwrap(status["losses"] as? [[String: Any]])
        XCTAssertEqual(drops.count, 1)
        for i in drops.indices {
            drops[i]["startIssues"] = nil
            drops[i]["lowIssues"] = nil
        }
        status["losses"] = drops
        status["folderIssues"] = nil
        status["lastComplete"] = nil
        status["writerRevision"] = 4
        state["status"] = status
        envelope["state"] = state
        envelope["revision"] = 4
        _ = try file.write(JSONSerialization.data(withJSONObject: envelope), replacing: saved.stamp)
        try helper.prepareForApp()
        XCTAssertEqual(helper.status?.compatible, false)
        XCTAssertEqual(try helper.inbox(), savedInbox)
        XCTAssertNil(helper.status?.folderIssues)
        XCTAssertEqual(helper.status?.lastMeasurement(.downloads), start + 900)
        XCTAssertEqual(helper.status?.diskHistory().first?.event.loss, 20 * gib)
        try sample(home, 2, 55, ignored: [TrackedFolder.downloads.location(in: home).path])
        XCTAssertEqual(helper.status?.compatible, true)
        XCTAssertEqual(helper.status?.folderIssues?[.downloads], .excluded)
        XCTAssertEqual(helper.status?.lastMeasurement(.downloads), start + 900)
        XCTAssertEqual(helper.status?.diskHistory().first?.event.loss, 35 * gib)
    }

    func testUpgradeKeepsV3DropsWithoutExpandingConsentOrTrustingOldHelper() throws {
        let home = try prepare()
        let helper = BackgroundProtection(home: home)
        try sample(home, 0, 110)
        try sample(home, 1, 55)
        let file = SupportFile(home: home, filename: "BackgroundProtection.json")
        let saved = try file.read()
        let alerts = try helper.inbox()
        var envelope = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(saved.data)) as? [String: Any])
        var state = try XCTUnwrap(envelope["state"] as? [String: Any])
        var status = try XCTUnwrap(state["status"] as? [String: Any])
        status["writerRevision"] = 3
        state["status"] = status
        envelope["state"] = state
        envelope["revision"] = 3
        _ = try file.write(JSONSerialization.data(withJSONObject: envelope), replacing: saved.stamp)
        try helper.prepareForApp()
        XCTAssertEqual(helper.status?.compatible, false)
        XCTAssertEqual(try helper.inbox(), alerts)
        XCTAssertEqual(try helper.inbox()?.measuredFolders, [])
        XCTAssertEqual(helper.status?.diskHistory().first?.event.loss, 55 * gib)
        try helper.setMode(.paused)
        XCTAssertThrowsError(try enable([.downloads], at: home))
        try helper.setMode(.enabled)
        try sample(home, 2, 52, uptime: 3000)
        XCTAssertEqual(helper.status?.compatible, true)
        XCTAssertEqual(helper.status?.diskHistory().count, 1)
        XCTAssertNil(helper.status?.disk?.warning)
    }
}
