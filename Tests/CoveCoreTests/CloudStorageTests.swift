import Darwin
import Foundation
import XCTest
@testable import CoveCore

final class CloudStorageTests: XCTestCase {
    private let fm = FileManager.default

    @discardableResult
    private func write(_ root: URL, _ path: String, count: Int = 8192) throws -> URL {
        let url = root.appending(path: path, directoryHint: .notDirectory)
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(repeating: 42, count: count).write(to: url, options: .atomic)
        return url
    }

    func testSelectionOnlyReleasesVerifiedDownloadsAndReportsProviderErrors() throws {
        let root = try fixture()
        let local = try write(root, "Videos/Film.mov")
        let keep = try write(root, "Keep.txt")
        let remote = try write(root, "Cloud.txt", count: 123)
        let busy = try write(root, "Busy.txt")
        let unknown = try write(root, "Unknown.txt")
        let monitor = CloudStorage(root: root, status: { url in
            if url == remote { return .cloudOnly }
            if url == unknown { throw CocoaError(.fileReadUnknown) }
            return .downloaded
        }, evict: { url in
            if url == busy { throw CocoaError(.fileWriteNoPermission) }
            XCTAssertEqual(url, local)
        })
        let report = try monitor.scan(root)
        XCTAssertEqual(report.folder, root)
        XCTAssertEqual(report.files.count, 5)
        let rules = IgnoreList(paths: [local.deletingLastPathComponent().path, keep.path])
        XCTAssertEqual(Set(try monitor.scan(root, ignoring: rules).files.map(\.url)), [remote, busy, unknown])
        XCTAssertEqual(Set(report.files.filter(\.canRelease).map(\.url)), [local, keep, busy])
        let cloudOnly = try XCTUnwrap(report.files.first { $0.url == remote })
        XCTAssertEqual(cloudOnly.status, .cloudOnly)
        XCTAssertEqual(cloudOnly.size, 123)
        XCTAssertEqual(cloudOnly.allocated, 0)
        XCTAssertEqual(report.files.first { $0.url == unknown }?.status, .uncertain)
        let results = monitor.release(report.files.filter { $0.url != keep })
        XCTAssertEqual(results.count, 4)
        XCTAssertEqual(results.filter { $0.failure == nil }.map(\.file.url), [local])
        XCTAssertTrue(report.files.allSatisfy { fm.fileExists(atPath: $0.url.path) })
    }

    func testGoalScanExcludesTrashCandidatesKeepersAndOtherSelections() throws {
        let home = try fixture()
        // Simulate a sync root also covered by the local scan.
        let root = home.appending(path: "Downloads", directoryHint: .isDirectory)
        let original = try write(root, "Original.txt")
        let copy = try write(root, "Copy.txt")
        let setup = try write(root, "Setup.pkg", count: 16_384)
        for (index, url) in [original, copy, setup].enumerated() {
            try fm.setAttributes([.modificationDate: Date(timeIntervalSince1970: 100 + Double(index))], ofItemAtPath: url.path)
        }
        let cleanup = try SmartCleanup(smart: CoveCore.Scanner(home: home).smartScan(), browsers: [], mail: [])
        let items = cleanup.sections.flatMap(\.items)
        XCTAssertEqual(Set(items.map(\.url)), [copy, setup])
        XCTAssertEqual(items.compactMap(\.keeper).map(\.url), [original])
        let selected = try write(root, "Selected/Document.txt")
        let ignored = try write(root, "Ignored.txt")
        let available = try write(root, "Personal/Local.pdf", count: 32_768)
        let storage = CloudStorage(root: root, status: { url in
            XCTAssertEqual(url, available)
            return .downloaded
        }, evict: { _ in XCTFail("The planner never removes files") })
        let goal = try XCTUnwrap(CleanupGoal(amount: 2_000_000, start: .init(available: 0, total: 5_000_000), volume: UUID()))
        let report = try storage.scanForGoal(goal, home: home, cleanup: cleanup,
                                             selected: [selected.deletingLastPathComponent()], ignoring: .init(paths: [ignored.path]))
        XCTAssertEqual(report.goalStart, goal.start.date)
        XCTAssertEqual(report.files.map(\.url), [available])
        XCTAssertEqual(report.total.eligible, FileItem.capture(available)?.allocated)
        XCTAssertNil(cleanup.plan(selecting: [available]))
        XCTAssertEqual(cleanup.review(remaining: goal.amount, selecting: [:]).shortfall, goal.amount - cleanup.bytes)
    }

    func testGoalCountsOnlyVerifiedDownloadsAndMeasuresProgressSeparately() throws {
        let home = try fixture()
        let root = home.appending(path: "iCloud", directoryHint: .isDirectory)
        let providers = home.appending(path: "CloudStorage", directoryHint: .isDirectory)
        let eligible = try write(root, "Local.pdf")
        let pinned = try write(root, "Pinned")
        let remote = try write(root, "CloudOnly")
        let uncertain = try write(root, "SyncError")
        try write(root, "Unfinished.part")
        let others = try ["OneDrive", "GoogleDrive-Personal", "Dropbox"].map { try write(providers, $0 + "/Shared.pdf") }
        let offline = try write(providers, "Dropbox/KeepOffline")
        try write(providers, "OneDrive/Unfinished.part")
        let storage = CloudStorage(root: root, providers: providers, pinned: { $0 == pinned || $0 == offline },
            status: { url in
                if url == remote { return .cloudOnly }
                if url == uncertain { throw CocoaError(.fileReadUnknown) }
                return .downloaded
            }, evict: { url in XCTAssertEqual(url, eligible) })
        let volume = UUID()
        let goal = try XCTUnwrap(CleanupGoal(amount: 1_000_000, start: .init(available: 100, total: 2_000_000), volume: volume))
        let report = try storage.scanForGoal(goal, home: home, cleanup: nil, selected: [], ignoring: .init())
        XCTAssertEqual(Set(report.files.map(\.url)), Set(others + [eligible]))
        XCTAssertEqual(report.total.eligible, FileItem.capture(eligible)?.allocated)
        XCTAssertGreaterThan(report.total.local, report.total.eligible)
        let changed = CloudStorage(root: root, status: { _ in .uncertain }, evict: { _ in XCTFail() })
        XCTAssertTrue(changed.release(report.files).allSatisfy { $0.failure != nil })
        let receipts = storage.release(report.files)
        XCTAssertEqual(receipts.filter { $0.failure == nil }.map(\.file.url), [eligible])
        XCTAssertTrue(report.files.allSatisfy { fm.fileExists(atPath: $0.url.path) })
        XCTAssertEqual(goal.remaining(at: goal.start, volume: volume), goal.amount)
        XCTAssertEqual(goal.remaining(at: .init(available: 600, total: 2_000_000), volume: volume), goal.amount - 500)
        XCTAssertNil(goal.remaining(at: goal.start, volume: UUID()))
        XCTAssertThrowsError(try storage.scanForGoal(goal, home: home.appending(path: "Missing"),
                                                     cleanup: nil, selected: [], ignoring: .init()))
    }

    func testRestrictsRootsSkipsLinksPackagesRepositoriesAndProtectedItems() throws {
        let base = try fixture()
        let root = base.appending(path: "Drive", directoryHint: .isDirectory)
        let good = try write(root, "Personal/File.txt")
        let outside = try write(base, "Drive-other/External.txt")
        try write(root, "Library/support.dat")
        try write(root, "Photos.photoslibrary/Database")
        try write(root, "App.app/Contents/Fake")
        try write(root, "Project/.git/info")
        try write(root, "Project/Nested/Source.swift")
        try write(root, ".hidden")
        try write(root, "Empty.txt", count: 0)
        try fm.linkItem(at: outside, to: root.appending(path: "HardLink"))
        try fm.createSymbolicLink(at: root.appending(path: "Link"), withDestinationURL: outside)
        try fm.createSymbolicLink(at: root.appending(path: "FolderLink"), withDestinationURL: outside.deletingLastPathComponent())
        let storage = CloudStorage(root: root, status: { url in
            XCTAssertEqual(url, good)
            return .downloaded
        }, evict: { _ in XCTFail("Scanning must be read only") })
        for folder in [base, outside.deletingLastPathComponent(), root.appending(path: "FolderLink"),
                       root.appending(path: "Project/Nested"), root.appending(path: "App.app/Contents")] {
            XCTAssertThrowsError(try storage.scan(folder))
        }
        let report = try storage.scan(root)
        XCTAssertGreaterThan(report.skipped, 0)
        XCTAssertEqual(report.files.map(\.url), [good])
    }

    func testRechecksPinsFileIdentityAndSyncBeforeEachRelease() throws {
        let root = try fixture()
        let file = try write(root, "Personal/Letter.txt")
        let pinned = try write(root, "Offline.txt")
        let folder = file.deletingLastPathComponent()
        let noEviction: @Sendable (URL) throws -> Void = { _ in XCTFail("Unexpected eviction") }
        let storage = CloudStorage(root: root, pinned: { $0 == pinned }, status: { _ in .downloaded }, evict: noEviction)
        let report = try storage.scan(root)
        XCTAssertFalse(try XCTUnwrap(report.files.first { $0.url == pinned }).canRelease)
        let approved = try XCTUnwrap(report.files.first { $0.url == file })
        XCTAssertTrue(approved.canRelease)
        let folderPin = CloudStorage(root: root, pinned: { $0 == folder }, status: { _ in .downloaded }, evict: noEviction)
        XCTAssertNotNil(folderPin.release([approved]).first?.failure)
        XCTAssertThrowsError(try folderPin.scan(folder))
        let lostSync = CloudStorage(root: root, status: { _ in .uncertain }, evict: noEviction)
        XCTAssertNotNil(lostSync.release([approved]).first?.failure)
        try write(folder, "Letter.txt")
        XCTAssertNotNil(storage.release([approved]).first?.failure)
        let current = try XCTUnwrap(storage.scan(folder).files.first)
        let changedDuringLookup = CloudStorage(root: root, status: { _ in
            try Data().write(to: folder.appending(path: ".git"))
            return .downloaded
        }, evict: noEviction)
        XCTAssertNotNil(changedDuringLookup.release([current]).first?.failure)
    }

    func testRealMetadataOnLocalFileNeverQualifies() throws {
        let root = try fixture()
        try write(root, "Local.txt")
        let storage = CloudStorage(root: root, status: CloudStorage.syncStatus, evict: { _ in XCTFail() })
        let file = try XCTUnwrap(storage.scan(root).files.first)
        XCTAssertEqual(file.status, .uncertain)
        XCTAssertNotNil(storage.release([file]).first?.failure)
    }

    func testDiscoversProvidersAndKeepsThirdPartyClientsReadOnly() throws {
        let home = try fixture()
        let root = home.appending(path: "Drive", directoryHint: .isDirectory)
        let providers = home.appending(path: "Library/CloudStorage", directoryHint: .isDirectory)
        let local = try write(root, "Shared.pdf")
        let remote = try write(root, "Online/Shared.pdf")
        let google = try write(providers, "GoogleDrive-me@example.com/My Drive/Shared.pdf")
        let dropbox = try write(providers, "Dropbox (Team)/Shared.pdf", count: 4096)
        let personal = try write(providers, "OneDrive-Personal/Notes.txt")
        let work = try write(providers, "OneDrive-Work/Old.txt")
        try fm.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -91 * 86_400)], ofItemAtPath: work.path)
        let ignored = try write(providers, "Dropbox/Excluded.txt")
        let unsupported = try write(providers, "DropboxBackup/Shared.pdf")
        let linked = providers.appending(path: "GoogleDrive-Link")
        try fm.createSymbolicLink(at: linked, withDestinationURL: root)
        let storage = CloudStorage(root: root, providers: providers, status: { url in
            XCTAssertTrue(url == local || url == remote, "Only iCloud can ask for a sync check")
            return url == local ? .downloaded : .cloudOnly
        }, evict: { url in XCTAssertEqual(url, local) })
        let report = try storage.scan(ignoring: IgnoreList(paths: [ignored.path]))
        XCTAssertNil(report.folder)
        XCTAssertEqual(Set(report.providers.keys), Set(CloudProvider.allCases))
        XCTAssertEqual(Set(report.files.map(\.url)), [local, remote, google, dropbox, personal, work])
        XCTAssertEqual(report.providers[.oneDrive]?.logical, 2 * 8192)
        XCTAssertEqual(Set(report.accounts.keys.map(\.name)), [
            "iCloud Drive", "GoogleDrive-me@example.com", "Dropbox (Team)", "Dropbox", "OneDrive-Personal", "OneDrive-Work"
        ])
        // An account whose only file is ignored remains listed with zero measured bytes.
        let empty = try XCTUnwrap(report.accounts.first { $0.key.name == "Dropbox" }?.value)
        XCTAssertEqual(empty.local, 0)
        XCTAssertEqual(empty.logical, 0)
        let oneDrive = report.accounts.keys.filter { $0.provider == .oneDrive }
        XCTAssertEqual(Set(oneDrive.map(\.name)), ["OneDrive-Personal", "OneDrive-Work"])
        for account in oneDrive {
            XCTAssertEqual(report.accounts[account]?.logical, 8192)
            XCTAssertEqual(report.accounts[account]?.local, report.files.first { $0.account == account }?.allocated)
        }
        XCTAssertEqual(report.providers[.iCloud]?.local, FileItem.capture(local)?.allocated)
        XCTAssertEqual(report.total.eligible, FileItem.capture(local)?.allocated)
        XCTAssertEqual(report.total.online, 1)
        XCTAssertEqual(report.total.protected, 4)
        XCTAssertEqual(report.total.local, report.files.reduce(0) { $0 + $1.allocated })
        XCTAssertEqual(report.total.logical, 5 * 8192 + 4096)
        XCTAssertEqual(report.possibleCopies, [local, google])
        XCTAssertEqual(report.files.filter { report.matches($0, filter: .old) }.map(\.url), [work])
        XCTAssertEqual(report.files.filter { report.matches($0, filter: .suggestions) }.map(\.url), [work])
        XCTAssertTrue(report.files.allSatisfy { !report.matches($0, filter: .large) })
        XCTAssertEqual(report.files.filter { report.matches($0, filter: .eligible) }.map(\.url), [local])
        XCTAssertEqual(storage.release(report.files).filter { $0.failure == nil }.map(\.file.url), [local])
        let focused = try storage.scan(google.deletingLastPathComponent())
        XCTAssertEqual(focused.files.map(\.url), [google])
        XCTAssertTrue(focused.possibleCopies.isEmpty)
        XCTAssertThrowsError(try storage.scan(unsupported.deletingLastPathComponent()))
        XCTAssertThrowsError(try storage.scan(linked))
    }

    func testDiscoveryWithoutICloudRespectsIgnoredAndPinnedFolders() throws {
        let home = try fixture()
        let providers = home.appending(path: "CloudStorage", directoryHint: .isDirectory)
        let file = try write(providers, "Dropbox/Report.txt")
        let pinned = try write(providers, "OneDrive/Pinned/Report.txt").deletingLastPathComponent()
        let storage = CloudStorage(root: home.appending(path: "Missing"), providers: providers, pinned: { $0 == pinned },
            status: { _ in XCTFail("No iCloud client here"); return .downloaded }, evict: { _ in XCTFail() })
        let report = try storage.scan()
        XCTAssertEqual(report.files.map(\.url), [file])
        XCTAssertTrue(report.possibleCopies.isEmpty)
        XCTAssertTrue(try storage.scan(ignoring: IgnoreList(paths: [providers.path])).files.isEmpty)
        XCTAssertThrowsError(try storage.scan(pinned))
    }

    func testCompareChecksContentAcrossAccountsAndLocalFolderWithoutChangingAnything() throws {
        let home = try fixture()
        let root = home.appending(path: "Drive", directoryHint: .isDirectory)
        let providers = home.appending(path: "Library/CloudStorage", directoryHint: .isDirectory)
        let folder = home.appending(path: "Documents", directoryHint: .isDirectory)
        let apple = try write(root, "Sample.pdf")
        let remote = try write(root, "Remote.pdf")
        let uncertain = try write(root, "Unknown.pdf")
        let other = try write(providers, "OneDrive-Work/Sample.pdf")
        try Data(repeating: 7, count: 8192).write(to: other)
        let renamed = try write(providers, "OneDrive-Personal/Renamed.pdf")
        let third = try write(providers, "Dropbox/Unrelated.png", count: 4096)
        let partial = try write(providers, "Dropbox/Unfinished.part")
        try fm.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -95 * 86_400)], ofItemAtPath: partial.path)
        let ignored = try write(providers, "Dropbox/Excluded.pdf")
        let local = try write(folder, "Saved.pdf")
        let extra = try write(folder, "Copy.png", count: 4096)
        let hidden = try write(folder, "Ignored.pdf")
        try write(folder, "Only here.txt", count: 64)
        try write(folder, "Local duplicate.txt", count: 64)
        var scanner = CoveCore.Scanner(home: home)
        scanner.ignored = IgnoreList(paths: [ignored.path, hidden.path])
        let storage = CloudStorage(root: root, providers: providers, status: { url in
            if url == remote { return .cloudOnly }
            return url == uncertain ? .uncertain : .downloaded
        }, evict: { _ in XCTFail("Comparison must never evict") })
        let scan = try storage.scan(ignoring: scanner.ignored)
        XCTAssertNil(scan.comparison)
        XCTAssertEqual(scan.possibleCopies, [apple, other])
        XCTAssertFalse(scan.matches(try XCTUnwrap(scan.files.first { $0.url == partial }), filter: .suggestions))
        let policy = IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES
        let original = getiopolicy_np(policy, IOPOL_SCOPE_THREAD)
        let report = try storage.compareCopies(in: nil, including: folder, scanner: scanner) { _, _ in
            XCTAssertEqual(getiopolicy_np(policy, IOPOL_SCOPE_THREAD), IOPOL_MATERIALIZE_DATALESS_FILES_OFF)
        }
        XCTAssertEqual(getiopolicy_np(policy, IOPOL_SCOPE_THREAD), original)
        let result = try XCTUnwrap(report.comparison)
        XCTAssertEqual(result.localFolder, folder)
        XCTAssertEqual(result.groups.count, 2)
        XCTAssertEqual(Set(result.groups.flatMap(\.cloud).map(\.url)), [apple, renamed, third])
        XCTAssertEqual(Set(result.groups.flatMap(\.local).map(\.url)), [local, extra])
        XCTAssertEqual(result.groups.flatMap(\.cloud).filter(\.canRelease).map(\.url), [apple])
        XCTAssertGreaterThanOrEqual(result.skipped, 2)
        XCTAssertEqual(Set(scan.files), Set(report.files))
        let cloud = try storage.compareCopies(in: nil, including: nil, scanner: scanner)
        XCTAssertEqual(cloud.comparison?.groups.count, 1)
        XCTAssertTrue(try XCTUnwrap(cloud.comparison?.groups.first).local.isEmpty)
        XCTAssertThrowsError(try storage.compareCopies(in: nil, including: root, scanner: scanner))
        XCTAssertThrowsError(try storage.compareCopies(in: nil, including: providers, scanner: scanner))
        XCTAssertEqual(getiopolicy_np(policy, IOPOL_SCOPE_THREAD), original)
        try write(root, "Sample.pdf.aria2")
        let stale = try XCTUnwrap(scan.files.first { $0.url == apple })
        XCTAssertNotNil(storage.release([stale]).first?.failure)
    }

    func testDraftReranksAndDropsReplacedFilesWithoutEviction() throws {
        let home = try fixture()
        try fm.createDirectory(at: home.appending(path: "Library/Application Support"), withIntermediateDirectories: true)
        let root = home.appending(path: "Drive", directoryHint: .isDirectory)
        let providers = home.appending(path: "Providers", directoryHint: .isDirectory)
        let a = try write(root, "A.txt")
        let b = try write(root, "B.txt")
        let pin = try write(root, "Pin.txt")
        let remote = try write(root, "Remote.txt")
        let other = try write(providers, "Dropbox/Manual.txt", count: 32768)
        let storage = CloudStorage(root: root, providers: providers, pinned: { $0 == pin },
            status: { $0 == remote ? .cloudOnly : .downloaded }, evict: { _ in XCTFail("No eviction") })
        let report = try storage.scan()
        XCTAssertEqual(report.total.online, 1)
        XCTAssertEqual(report.total.pinned, 1)
        let ranked = report.files.filter { report.matches($0, filter: .ranked) }
        XCTAssertEqual(ranked.first?.url, other)
        XCTAssertEqual(Set(ranked.map(\.url)), [a, b, other])
        let manual = try XCTUnwrap(ranked.first)
        XCTAssertEqual(report.total.guided, manual.allocated)
        XCTAssertFalse(storage.verifyProvider(manual, ignoring: .init()))
        let draft = try CloudDraft(report: report, selected: [a, b], filter: .ranked, provider: nil, account: nil)
        try draft.save(home: home)
        let loaded = try XCTUnwrap(CloudDraft.load(home: home))
        XCTAssertEqual(loaded.restore(report), [a, b])
        try write(root, "B.txt")
        XCTAssertEqual(loaded.restore(try storage.scan()), [a])
        XCTAssertThrowsError(try CloudDraft(report: report, selected: [pin], filter: .all, provider: nil, account: nil))
        XCTAssertNil(try CloudDraft.load(home: home, now: .now.addingTimeInterval(604801)))
        XCTAssertNil(try CloudDraft.load(home: home))
    }

    func testCloudPauseAndResumePreservesInventoryAndComparison() async throws {
        let home = try fixture()
        let root = home.appending(path: "Drive", directoryHint: .isDirectory)
        for index in 0..<130 { try write(root, "File-\(index).txt") }
        let storage = CloudStorage(root: root, status: { _ in .downloaded }, evict: { _ in XCTFail("Read only") })
        for compare in [false, true] {
            let signal = DispatchSemaphore(value: 0)
            let pacing = CarePacing { waiting, _ in if waiting { signal.signal() } }
            let job = Task.detached {
                try CarePacing.$current.withValue(pacing) {
                    if compare {
                        return try storage.compareCopies(in: nil, including: nil, scanner: .init(home: home)) { stage, value in
                            if stage == "Comparing local file contents" && value == 0 { pacing.setPaused(true) }
                        }
                    }
                    return try storage.scan { _, value in if value == 128 { pacing.setPaused(true) } }
                }
            }
            XCTAssertEqual(signal.wait(timeout: .now() + 10), .success)
            pacing.setPaused(false)
            let result = try await job.value
            XCTAssertEqual(result.files.count, 130)
            if compare { XCTAssertEqual(result.comparison?.groups.first?.cloud.count, 130) }
        }
    }

    func testCancellationStopsScanAndRelease() async throws {
        let root = try fixture()
        try write(root, "File.txt")
        let storage = CloudStorage(root: root, status: { _ in .downloaded }, evict: { _ in XCTFail() })
        let files = try storage.scan(root).files
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            XCTAssertNotNil(storage.release(files).first?.failure)
            XCTAssertThrowsError(try storage.scan(root)) { XCTAssertTrue($0 is CancellationError) }
            XCTAssertThrowsError(try storage.compareCopies(in: root, including: nil, scanner: .init(home: root))) {
                XCTAssertTrue($0 is CancellationError)
            }
        }
        try await task.value
    }

    func testInventoryRestartIncrementalComparisonAndHistory() throws {
        let home = try fixture()
        try fm.createDirectory(at: home.appending(path: "Library/Application Support"), withIntermediateDirectories: true)
        let root = home.appending(path: "Cloud", directoryHint: .isDirectory)
        let keep = try write(root, "Folder/keep")
        let copy = try write(root, "Folder/copy")
        let pin = try write(root, "pin")
        let remote = try write(root, "online")
        for i in 0..<103 { try write(root, "item\(i)", count: i + 1) }
        func storage() -> CloudStorage {
            CloudStorage(root: root, pinned: { $0 == pin }, status: { $0 == remote ? .cloudOnly : .downloaded },
                         evict: { _ in XCTFail("Inventory cannot evict") })
        }
        let start = Date.now
        func run(_ action: CloudInventory.Action, _ page: Int = 0, budget: Int = 2000, date: Date? = nil) throws -> CloudInventory {
            try XCTUnwrap(storage().inventory(home: home, ignoring: .init(), action: action, page: page, limit: budget, now: date ?? start))
        }
        let first = try run(.resume, budget: 8)
        XCTAssertGreaterThan(first.folders, 0)
        let complete = try run(.resume)
        XCTAssertEqual(complete.folders, 0)
        XCTAssertEqual(complete.examined, 107)
        XCTAssertEqual(complete.rows.count, 100)
        XCTAssertEqual(try run(.page, 1).rows.count, 7)
        XCTAssertEqual(complete.candidates, 2)
        XCTAssertEqual(try run(.compare, budget: 1).compared, 1)
        XCTAssertEqual(try run(.compare).pairs, 1)
        let later = start.addingTimeInterval(120)
        let refresh = try run(.refresh, date: later)
        XCTAssertEqual(refresh.reused, 2)
        XCTAssertEqual(refresh.accounts.first?.previous, complete.accounts.first?.local)
        try Data(repeating: 7, count: 8192).write(to: copy, options: .atomic)
        let stale = try run(.compare, date: later)
        XCTAssertEqual(stale.failed, 1)
        XCTAssertEqual(stale.pairs, 0)
        XCTAssertEqual(try run(.refresh, date: later).reused, 1)
        XCTAssertEqual(try run(.compare, date: later).pairs, 0)
        let changed = try XCTUnwrap(storage().inventory(home: home, ignoring: .init(paths: [keep.path]), action: .resume))
        XCTAssertEqual(changed.examined, 106)
        XCTAssertNil(changed.accounts.first?.previous)
        XCTAssertNil(try storage().inventory(home: home, ignoring: .init(), action: .forget))
        XCTAssertTrue(fm.fileExists(atPath: copy.path))
    }

    func testWholeInventoryQueryAndFreshBulkReview() throws {
        let home = try fixture()
        try fm.createDirectory(at: home.appending(path: "Library/Application Support"), withIntermediateDirectories: true)
        let root = home.appending(path: "Cloud", directoryHint: .isDirectory)
        for n in 0..<105 { try write(root, "file\(n).txt") }
        let last = try write(root, "z_test%.txt")
        let remote = try write(root, "online")
        let pin = try write(root, "pin")
        let pending = try write(root, "uploading")
        try fm.setAttributes([.modificationDate: Date.now.addingTimeInterval(-100*86400)], ofItemAtPath: last.path)
        let storage = CloudStorage(root: root, pinned: { $0 == pin },
            status: { $0 == remote ? .cloudOnly : $0 == pending ? .uncertain : .downloaded },
            evict: { _ in XCTFail("Review or replacement must never evict") })
        var query = CloudInventory.Query()
        query.order = .name
        func search(_ action: CloudInventory.Action = .page) throws -> CloudInventory {
            try XCTUnwrap(storage.inventory(home: home, ignoring: .init(), action: action, query: query))
        }
        let all = try search(.resume)
        XCTAssertEqual(all.online, 1)
        XCTAssertEqual(all.count, 109)
        XCTAssertFalse(all.rows.contains { $0.id == last })
        query.search = "_TEST%"
        let item = try XCTUnwrap(search().rows.first?.file)
        XCTAssertEqual(item.url, last)
        query.search = ""
        query.account = root.path
        query.order = .oldest
        query.filter = .recommended
        XCTAssertEqual(try search().rows.map(\.id), [last])
        query.filter = .eligible
        XCTAssertEqual(try search().count, 106)
        query.filter = .protected
        let protected = try search().rows.map(\.file)
        XCTAssertEqual(Set(protected.map(\.url)), [pin, pending])
        func prepare(_ files: [CloudFile], excluding: Set<URL> = []) throws -> CloudReport {
            try storage.reviewDownloads(files, home: home, goal: nil, cleanup: nil, selected: excluding, ignoring: .init())
        }
        XCTAssertThrowsError(try prepare([item] + protected))
        XCTAssertThrowsError(try prepare([item, item]))
        XCTAssertThrowsError(try prepare([item], excluding: [last]))
        XCTAssertEqual(try prepare([item]).total.eligible, item.allocated)
        try Data([0]).write(to: last, options: .atomic)
        XCTAssertThrowsError(try prepare([item]))
        XCTAssertNotNil(storage.release([item]).first?.failure)
    }

    func testFolderMapBreakdownGrowthAndGoalRanking() throws {
        let home = try fixture()
        try fm.createDirectory(at: home.appending(path: "Library/Application Support"), withIntermediateDirectories: true)
        let root = home.appending(path: "Cloud", directoryHint: .isDirectory)
        let folder = root.appending(path: "Work", directoryHint: .isDirectory)
        let small = try write(folder, "small.txt")
        let pin = try write(folder, "pinned.txt")
        let pending = try write(folder, "Busy.txt")
        let online = try write(folder, "sub/online.txt")
        let large = try write(folder, "sub/large.txt", count: 65536)
        _ = try write(root, "Work2/unrelated.txt")
        let storage = CloudStorage(root: root, pinned: { $0 == pin },
            status: { $0 == online ? .cloudOnly : $0 == pending ? .uncertain : .downloaded },
            evict: { _ in XCTFail("The map never evicts") })
        var q = CloudInventory.Query()
        let now = Date.now
        func read(_ action: CloudInventory.Action = .page, seconds: Double = 0) throws -> CloudInventory {
            try XCTUnwrap(storage.inventory(home: home, ignoring: .init(), action: action, query: q,
                                           now: now.addingTimeInterval(seconds)))
        }
        let all = try read(.resume)
        XCTAssertEqual(all.branches.first?.local, all.accounts.first?.local)
        q.account = root.path
        let old = try XCTUnwrap(read().branches.first { $0.id == folder.path })
        XCTAssertEqual(old.online, 1)
        XCTAssertGreaterThan(old.protected, 0)
        XCTAssertEqual(old.eligible + old.protected, old.local)
        XCTAssertNil(old.previous)
        q.folder = folder.path
        let nested = try read()
        XCTAssertEqual(nested.branches.count, 2)
        XCTAssertEqual(nested.count, 5)
        XCTAssertEqual(nested.branches.reduce(0) { $0+$1.local }, old.local)
        q.directOnly = true
        XCTAssertEqual(try read().count, 3)
        q.directOnly = false
        q.goalGap = 8192
        XCTAssertEqual(try read().rows.map(\.id), [small,large])
        q.goalGap = nil
        q.folder = nil
        _ = try write(folder, "new.txt")
        let updated = try XCTUnwrap(read(.refresh, seconds: 120).branches.first { $0.id == folder.path })
        XCTAssertEqual(updated.previous, old.local)
        XCTAssertGreaterThan(updated.local, old.local)
    }

    func testSavedIndexRejectsLinkedFile() throws {
        let home = try fixture()
        let support = home.appending(path: "Library/Application Support/DiskCove")
        try fm.createDirectory(at: support, withIntermediateDirectories: true)
        let data = try write(home, "Keep.txt")
        try fm.createSymbolicLink(at: support.appending(path: "CloudInventory.sqlite"), withDestinationURL: data)
        let storage = CloudStorage(root: home, status: { _ in .cloudOnly }, evict: { _ in XCTFail() })
        XCTAssertThrowsError(try storage.inventory(home: home, ignoring: .init(), action: .resume))
        XCTAssertEqual(try Data(contentsOf: data), Data(repeating: 42, count: 8192))
    }
}
