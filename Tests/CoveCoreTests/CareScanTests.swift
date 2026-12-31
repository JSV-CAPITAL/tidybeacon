import Foundation
import XCTest
import os
@testable import CoveCore

final class CareScanTests: XCTestCase {
    private func prepare() throws -> URL {
        let home = try fixture()
        let fm = FileManager.default
        for path in ["Apps/Example.app/Contents/MacOS", "Library/LaunchAgents", "Library/Logs", "Downloads",
                     "Library/Caches/Google/Chrome/Default/Cache/Cache_Data"] {
            try fm.createDirectory(at: home.appending(path: path), withIntermediateDirectories: true)
        }
        let info = ["CFBundlePackageType": "APPL", "CFBundleIdentifier": "org.example.App",
                    "CFBundleShortVersionString": "1", "CFBundleExecutable": "Example",
                    "SUFeedURL": "https://example.invalid/feed"]
        let app = home.appending(path: "Apps/Example.app/Contents")
        try PropertyListEncoder().encode(info).write(to: app.appending(path: "Info.plist"))
        let binary = app.appending(path: "MacOS/Example")
        try Data("fixture".utf8).write(to: binary)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: binary.path)
        for label in ["org.example.good", "org.example.missing"] {
            let helper = ["Label": label, "Program": label.hasSuffix(".good") ? binary.path : home.appending(path: "missing").path]
            try PropertyListEncoder().encode(helper).write(to: home.appending(path: "Library/LaunchAgents/\(label).plist"))
        }
        for name in ["Downloads/A", "Downloads/B", "Library/Caches/Google/Chrome/Default/Cache/Cache_Data/item"] {
            try Data(repeating: 123, count: 4096).write(to: home.appending(path: name))
        }
        return home
    }

    static func scan(_ home: URL, options: CareOptions = .init(),
                             retry: (report: CareReport, tool: CareTool)? = nil,
                             catalog: AppCatalog = AppCatalog { XCTFail("Unexpected catalog access"); return Data() },
                             running: Set<String> = [], ignoring: IgnoreList = .init(), advanced: AdvancedStorage? = nil,
                             xcodeIsBusy: @Sendable () -> Bool = XcodeStorage.isBusy,
                             processContext: @MainActor @Sendable () -> CarePerformance.Context = { .init() },
                             preview: (@Sendable (ScanPreview) -> Void)? = nil,
                             progress: @Sendable (String, Int) -> Void = { _, _ in }) async throws -> CareReport {
        var scanner = CoveCore.Scanner(home: home)
        scanner.onPreview = preview
        scanner.ignored = ignoring
        let apps = home.appending(path: "Apps", directoryHint: .isDirectory)
        let startup = StartupItems(home: home, library: home.appending(path: "Shared")) { arguments in
            XCTAssertEqual(arguments.first, "print-disabled")
            return "disabled services = {\n}"
        }
        return try await scanner.careScan(options: options, retry: retry, applications: Applications(home: home, applications: apps),
            browsers: BrowserStorage(home: home), mail: MailDownloads(home: home),
            integrity: AppIntegrity { app in
                XCTAssertTrue(options.includeIntegrity)
                return IntegrityRow(app: app, status: .adHoc)
            }, startup: startup, leftovers: Leftovers(home: home, applications: apps), catalog: catalog,
            advancedStorage: advanced, xcodeIsBusy: xcodeIsBusy, isRunning: { id in
                if id == "com.apple.mail" { XCTAssertTrue(options.includeMail) }
                return running.contains(id)
            }, isKnown: { _ in false }, processContext: processContext, visibleApps: { [:] }, progress: progress)
    }

    func testIndividualCategoriesAndSharedInventoryRetries() async throws {
        let home = try prepare()
        for chosen in CareOptions.standard {
            var options = CareOptions(includeIntegrity: false)
            options.excluded = CareOptions.standard.subtracting([chosen])
            let seen = OSAllocatedUnfairLock(initialState: [CareTool]())
            let result = try await Self.scan(home, options: options, preview: { preview in
                if case .check(let reading) = preview { seen.withLock { $0.append(reading.id) } }
            })
            XCTAssertEqual(seen.withLock { $0 }, [chosen])
            XCTAssertEqual(result.checks.filter { $0.status != .off }.map(\.id), [chosen])
            XCTAssertEqual(result.smart.files != nil, chosen == .files)
            XCTAssertEqual(result.smart.duplicates != nil, chosen == .duplicates)
            XCTAssertEqual(result.smart.coverage.isEmpty, ![.files, .duplicates].contains(chosen))
            XCTAssertEqual(result.browsers != nil, chosen == .browser)
            XCTAssertEqual(result.startupFlags.isEmpty, chosen != .startup)
            XCTAssertEqual(result.cleanup.sections.contains { $0.id == .copies }, chosen == .duplicates)
            let retry = try await Self.scan(home, options: options, retry: (result, chosen))
            XCTAssertEqual(retry.checks.filter { $0.checkedAt != nil }.map(\.id), [chosen])
            XCTAssertEqual(retry.smart.duplicates != nil, chosen == .duplicates)
        }
        var onlyImages = CareOptions(includeIntegrity: false, includeSimilar: true)
        onlyImages.excluded = CareOptions.standard
        let images = try await Self.scan(home, options: onlyImages)
        XCTAssertNotNil(images.smart.similar)
        XCTAssertNil(images.smart.duplicates)
        XCTAssertNil(images.smart.files)
        var quick = CareOptions.quick
        quick.excluded = CareOptions.standard.subtracting([.agents])
        let result = try await Self.scan(home, options: quick)
        XCTAssertEqual(result.checks.map(\.id), [.agents])
        quick.excluded.insert(.agents)
        do {
            _ = try await Self.scan(home, options: quick)
            XCTFail("An empty scan must not look successful")
        } catch CareRetryError.empty {}
    }

    func testDeepPauseResumesSameScanAndCancelWakesPausedWorker() async throws {
        let home = try prepare()
        for cancel in [false, true] {
            let waiting = OSAllocatedUnfairLock(initialState: false)
            let events = OSAllocatedUnfairLock(initialState: [CareTool]())
            let control = CarePacing(busy: { false }) { paused, _ in waiting.withLock { $0 = paused } }
            defer { control.setPaused(false) }
            let task = Task.detached {
                try await CarePacing.$current.withValue(control) {
                    try await Self.scan(home, preview: { preview in
                        if case .check(let check) = preview {
                            events.withLock { $0.append(check.id) }
                            if check.id == .cleanup { control.setPaused(true) }
                        }
                    })
                }
            }
            let deadline = ContinuousClock.now + .seconds(10)
            while !waiting.withLock({ $0 }), ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(10))
            }
            XCTAssertTrue(waiting.withLock { $0 })
            XCTAssertEqual(events.withLock { $0 }, [.cleanup])
            if cancel {
                task.cancel()
                do { _ = try await task.value; XCTFail("Paused scan returned a report") }
                catch is CancellationError {}
            } else {
                control.setPaused(false)
                let report = try await task.value
                XCTAssertEqual(events.withLock { $0.filter { $0 == .cleanup }.count }, 1)
                XCTAssertEqual(report.smart.duplicates?.groups.count, 1)
            }
        }
    }

    func testAdaptiveCheckpointsRespondToPowerLoadAndLatency() throws {
        for scenario in ["idle", "busy", "power", "latency"] {
            let limited = OSAllocatedUnfairLock(initialState: false)
            let control = CarePacing(busy: { scenario == "busy" }, conservingPower: { scenario == "power" }) { _, slow in
                limited.withLock { $0 = slow }
            }
            control.observeLatency(.milliseconds(scenario == "latency" ? 40 : 1))
            try CarePacing.$current.withValue(control) { try CarePacing.checkpoint() }
            XCTAssertEqual(limited.withLock { $0 }, scenario != "idle")
            XCTAssertEqual(control.allowOverlap, scenario == "idle")
            control.stop()
            control.setPaused(true)
            XCTAssertThrowsError(try CarePacing.$current.withValue(control) { try CarePacing.checkpoint() })
            XCTAssertNil(CarePacing.current)
        }
    }

    func testUserInteractionThrottlesOnlyIntermediateProgressAndExpires() throws {
        let control = CarePacing(busy: { true }) { _, _ in }
        try CarePacing.$current.withValue(control) { try CarePacing.checkpoint() }
        let start = ContinuousClock.now
        XCTAssertTrue(control.shouldPublish("Read", 1, at: start))
        XCTAssertFalse(control.shouldPublish("Read", 2, at: start + .milliseconds(60)))
        XCTAssertTrue(control.shouldPublish("Read", 3, at: start + .milliseconds(90)))
        control.interacting(at: start + .milliseconds(100))
        XCTAssertFalse(control.shouldPublish("Read", 4, at: start + .milliseconds(190)))
        XCTAssertTrue(control.shouldPublish("Compare", 0, at: start + .milliseconds(200)))
        XCTAssertTrue(control.shouldPublish("Compare", 1, at: start + .milliseconds(210)))
        XCTAssertFalse(control.shouldPublish("Compare", 2, at: start + .milliseconds(310)))
        XCTAssertTrue(control.shouldPublish("Compare", 3, at: start + .milliseconds(320)))
    }

    func testPreviewDeliveryFavorsFirstAndVisiblePagesAndPreservesOrder() throws {
        var queue = CarePreviews()
        let home = try fixture()
        func page(_ kind: SmartCleanup.Category, _ n: Int64) -> ScanPreview {
            .review(.init(id: kind, items: [], bytes: n, home: home))
        }
        XCTAssertTrue(queue.enqueue(page(.logs, 1)))
        XCTAssertFalse(queue.enqueue(page(.logs, 2)))
        XCTAssertFalse(queue.enqueue(page(.caches, 3)))
        XCTAssertFalse(queue.enqueue(page(.caches, 4)))
        XCTAssertFalse(queue.enqueue(page(.caches, 5)))
        for expected: Int64 in [1, 3, 4, 5, 2] {
            XCTAssertTrue(queue.needsDelivery())
            guard case .review(let value) = queue.next(visible: [.caches]) else { return XCTFail("Missing page") }
            XCTAssertEqual(value.bytes, expected)
        }
        XCTAssertNil(queue.next(visible: []))
        XCTAssertFalse(queue.enqueue(page(.caches, 6)))
        XCTAssertTrue(queue.needsDelivery())
        XCTAssertNotNil(queue.next(visible: []))
        XCTAssertFalse(queue.needsDelivery())
        XCTAssertTrue(queue.enqueue(page(.logs, 7)))
    }

    func testExpandedPreviewCategoriesShareDelivery() throws {
        var queue = CarePreviews()
        let home = try fixture()
        for kind in [SmartCleanup.Category.logs, .caches] {
            for i: Int64 in 1...4 {
                _ = queue.enqueue(.review(.init(id: kind, items: [], bytes: i, home: home)))
            }
        }
        for index in 0..<8 {
            guard case .review(let page) = queue.next(visible: [.logs, .caches]) else { return XCTFail("Missing page") }
            XCTAssertEqual(page.id, index.isMultiple(of: 2) ? .logs : .caches)
            XCTAssertEqual(page.bytes, Int64(index / 2 + 1))
        }
        XCTAssertFalse(queue.needsDelivery())
    }

    func testPreviewDeliveryBudgetRespondsToInputAndLatency() {
        let control = CarePacing(busy: { false }) { _, _ in }
        let start = ContinuousClock.now
        let normal = control.previewBudget(at: start)
        let idle = control.reviewInterval(at: start)
        control.interacting(at: start)
        let active = control.previewBudget(at: start)
        let duringInput = control.reviewInterval(at: start)
        XCTAssertGreaterThan(duringInput, idle)
        XCTAssertEqual(control.reviewInterval(at: start + .milliseconds(221)), idle)
        XCTAssertLessThan(active.pages, normal.pages)
        XCTAssertGreaterThan(active.delayMS, normal.delayMS)
        // At 64 entries per page, don't spend more than 64 ms waiting to deliver 4,096 rows.
        let pages = 4096 / SmartCleanup.Section.pageSize
        XCTAssertLessThanOrEqual((pages - 1) / max(1, active.pages) * active.delayMS, 64)
        XCTAssertEqual(control.previewBudget(at: start + .milliseconds(221)).pages, normal.pages)
        control.observeLatency(.milliseconds(40))
        XCTAssertGreaterThan(control.reviewInterval(), duringInput)
        control.interacting()
        XCTAssertLessThan(control.previewBudget().pages, active.pages)
        XCTAssertGreaterThan(control.previewBudget().delayMS, active.delayMS)
        XCTAssertEqual(control.reviewInterval(at: .now + .seconds(3)), idle)
        XCTAssertLessThan(control.previewBudget(at: start + .seconds(1)).pages, normal.pages)
        XCTAssertEqual(control.previewBudget(at: .now + .seconds(3)).pages, normal.pages)
    }

    func testSlowUIStillGetsFirstCountAndResets() {
        let control = CarePacing { _, _ in }
        control.observeLatency(.milliseconds(55))
        let start = ContinuousClock.now
        XCTAssertTrue(control.shouldPublish("Read", 0, at: start))
        XCTAssertFalse(control.shouldPublish("Read", 0, at: start))
        XCTAssertTrue(control.shouldPublish("Read", 1, at: start))
        XCTAssertFalse(control.shouldPublish("Read", 200, at: start + .milliseconds(100)))
        XCTAssertTrue(control.shouldPublish("Read", 201, at: start + .milliseconds(180)))
        XCTAssertTrue(control.shouldPublish("Read", 0, at: start + .milliseconds(181)))
    }

    func testDeepProgressLimitsIntermediateCountsOnly() {
        let control = CarePacing { _, _ in }
        let start = ContinuousClock.now
        XCTAssertTrue(control.shouldPublish("Read", 0, at: start))
        XCTAssertTrue(control.shouldPublish("Read", 64, at: start))
        XCTAssertFalse(control.shouldPublish("Read", 128, at: start + .milliseconds(39)))
        XCTAssertTrue(control.shouldPublish("Read", 256, at: start + .milliseconds(40)))
        XCTAssertTrue(control.shouldPublish("Compare", 320, at: start + .milliseconds(41)))
        XCTAssertTrue(control.shouldPublish("Compare", -1, at: start + .milliseconds(42)))
    }

    func testQuickReviewExcludesPersonalFilesAndNeverChecksOnline() async throws {
        let home = try prepare()
        let log = home.appending(path: "Library/Logs/old.log")
        let installer = home.appending(path: "Downloads/Test.pkg")
        for url in [log, installer] {
            try Data(repeating: 5, count: 4096).write(to: url)
            try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1)], ofItemAtPath: url.path)
        }
        var quick = CareOptions.quick
        quick.includeUpdates = true
        quick.includeSimilar = true
        quick.fileFolders = [home.appending(path: "Downloads")]
        let report = try await Self.scan(home, options: quick)
        XCTAssertTrue(report.options.isQuick)
        XCTAssertEqual(report.checks.map(\.id), [.cleanup, .browser, .startup, .running, .agents])
        XCTAssertEqual(report.cleanup.sections.map(\.id), [.logs, .browser])
        XCTAssertEqual(report.cleanup.plan(selecting: [log])?.count, 1)
        XCTAssertNil(report.cleanup.plan(selecting: [installer]))
        XCTAssertNil(report.smart.files)
        XCTAssertNil(report.smart.downloads)
        XCTAssertNil(report.smart.duplicates)
        XCTAssertNil(report.smart.similar)
        XCTAssertTrue(report.smart.xcode.isEmpty)
        XCTAssertNil(report.updates)
        let retry = try await Self.scan(home, options: quick, retry: (report, .cleanup))
        XCTAssertEqual(retry.cleanup.sections.map(\.id), [.logs, .browser])
        do {
            _ = try await Self.scan(home, options: quick, retry: (report, .duplicates))
            XCTFail("A Quick retry must not expand its scope")
        } catch CareRetryError.disabled {}
    }

    func testDeepAfterQuickRechecksDiskAndNeverCarriesSelections() async throws {
        let home = try prepare()
        let quick = try await Self.scan(home, options: .quick)
        let cache = try XCTUnwrap(quick.cleanup.sections.first?.items.first)
        let picks = [cache.url: cache.bytes]
        let excluded = home.appending(path: "Downloads/A")
        let changed = try await Self.scan(home, ignoring: IgnoreList(paths: [cache.url.path, excluded.path]))
        XCTAssertFalse(changed.options.isQuick)
        XCTAssertEqual(changed.checks.count, CareTool.allCases.count)
        XCTAssertNil(changed.cleanup.plan(selecting: [cache.url]))
        XCTAssertEqual(changed.smart.duplicates?.groups.count, 0)
        let deep = try await Self.scan(home)
        XCTAssertEqual(deep.smart.duplicates?.groups.count, 1)
        XCTAssertTrue(deep.retainedPicks(picks, from: quick).isEmpty)
        try Data("edited during review".utf8).write(to: excluded, options: .atomic)
        let refreshed = try await Self.scan(home)
        XCTAssertEqual(refreshed.smart.duplicates?.groups.count, 0)
    }

    func testInterimCheckCountsMatchTheReportAndRetryOnlyPublishesFreshChecks() async throws {
        let home = try prepare()
        let checks = OSAllocatedUnfairLock(initialState: [CareCheck]())
        let preview: @Sendable (ScanPreview) -> Void = {
            if case .check(let value) = $0 { checks.withLock { $0.append(value) } }
        }
        let result = try await Self.scan(home, preview: preview) { stage, _ in
            if stage == "Comparing file contents" {
                XCTAssertEqual(checks.withLock { $0.map(\.id) }, [.cleanup, .browser, .files])
            }
        }
        let received = checks.withLock { $0 }
        XCTAssertEqual(received.count, result.checks.filter { $0.status != .off }.count)
        XCTAssertEqual(Set(received.map(\.id)).count, received.count)
        for value in received {
            let check = try XCTUnwrap(result.checks.first { $0.id == value.id })
            XCTAssertEqual(value.status, check.status)
            XCTAssertEqual(value.count, check.count)
            XCTAssertEqual(value.bytes, check.bytes)
        }
        checks.withLock { $0 = [] }
        _ = try await Self.scan(home, retry: (result, .duplicates), preview: preview)
        XCTAssertEqual(checks.withLock { $0.map(\.id) }, [.files, .duplicates])
    }

    func testDeepReviewPrecedesComparisonsAndSurvivesAnUnavailableCatalog() async throws {
        let home = try prepare()
        let cache = home.appending(path: "Library/Caches/old.data")
        let log = home.appending(path: "Library/Logs/old.log")
        let old = Date(timeIntervalSince1970: 1)
        for path in [cache, log, home.appending(path: "Downloads/older.pkg")] {
            try Data(repeating: 1, count: 4096).write(to: path)
            try FileManager.default.setAttributes([.modificationDate: old], ofItemAtPath: path.path)
        }
        let early = OSAllocatedUnfairLock(initialState: [SmartCleanup.Section]())
        let options = CareOptions(includeUpdates: true)
        let catalog = AppCatalog {
            try await Task.sleep(for: .milliseconds(30))
            XCTAssertEqual(early.withLock { $0.map(\.id) }, [.caches, .logs, .browser, .installers, .copies])
            try Data(repeating: 2, count: 4096).write(to: cache, options: .atomic)
            try FileManager.default.setAttributes([.modificationDate: old], ofItemAtPath: cache.path)
            throw URLError(.notConnectedToInternet)
        }
        let care = try await Self.scan(home, options: options, catalog: catalog, preview: { preview in
            if case .review(let section) = preview { early.withLock { $0.append(section) } }
        }) { phase, _ in
            if phase == Kind.logs.rawValue { XCTAssertEqual(early.withLock { $0.map(\.id) }, [.caches]) }
            if phase == "Comparing file contents" {
                XCTAssertEqual(early.withLock { $0.map(\.id) }, [.caches, .logs, .browser])
            }
        }
        XCTAssertEqual(Set(care.checks.filter { $0.status != .off }.map(\.id)), options.enabledChecks)
        XCTAssertEqual(care.checks.first { $0.id == .updates }?.status, .unavailable)
        let sections = early.withLock { $0 }
        let browser = try XCTUnwrap(sections.first { $0.id == .browser }?.items.first)
        let copy = try XCTUnwrap(care.cleanup.sections.first { $0.id == .copies }?.items.first)
        let keeper = try XCTUnwrap(copy.keeper)
        var draft = Dictionary(uniqueKeysWithValues: sections.flatMap(\.items).map { ($0.url, $0.bytes) })
        XCTAssertEqual(draft.count, 5)
        draft[home.appending(path: "Downloads/older.pkg")] = nil
        draft[keeper.url] = keeper.allocated
        let browsers = BrowserStorage(home: home)
        let picks = try care.retainedPreviewPicks(draft, from: sections, browsers: browsers) { _ in false }
        let logBytes = try XCTUnwrap(draft[log])
        XCTAssertEqual(picks, [log: logBytes, browser.url: browser.bytes])
        XCTAssertEqual(care.cleanup.plan(selecting: Set(picks.keys))?.count, 2)
        let running = try care.retainedPreviewPicks(draft, from: sections, browsers: browsers) { $0 == "com.google.Chrome" }
        XCTAssertEqual(Set(running.keys), [log])
        try Data(repeating: 2, count: 4096).write(to: browser.url.appending(path: "item"), options: .atomic)
        let changed = try care.retainedPreviewPicks(draft, from: sections, browsers: browsers) { _ in false }
        XCTAssertEqual(changed, [log: logBytes])
        let ignored = try await Self.scan(home, ignoring: IgnoreList(paths: [log.path]))
        XCTAssertTrue(try ignored.retainedPreviewPicks(draft, from: sections, browsers: browsers) { _ in false }.isEmpty)
        try FileManager.default.removeItem(at: browser.url)
        let missing = try care.retainedPreviewPicks(draft, from: sections, browsers: browsers) { _ in false }
        XCTAssertEqual(missing, [log: logBytes])
        XCTAssertTrue(FileManager.default.fileExists(atPath: log.path))
    }

    func testLogReviewStreamsDisjointPagesAndRechecksChoicesAcrossPages() async throws {
        let home = try prepare()
        let size = SmartCleanup.Section.pageSize
        for index in 0..<(size * 3 + 3) {
            let path = home.appending(path: "Library/Logs/\(index).log")
            try Data(repeating: 1, count: 4096).write(to: path)
            try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1)], ofItemAtPath: path.path)
        }
        var options = CareOptions(includeIntegrity: false)
        options.excluded = CareOptions.standard.subtracting([.cleanup])
        let snapshots = OSAllocatedUnfairLock(initialState: [SmartCleanup.Section]())
        let result = try await Self.scan(home, options: options, preview: {
            if case .review(let section) = $0, section.id == .logs { snapshots.withLock { $0.append(section) } }
        })
        let pages = snapshots.withLock { $0 }
        XCTAssertEqual(pages.map { $0.items.count }, [size, size, size, 3])
        let entries = pages.flatMap(\.items)
        let report = try XCTUnwrap(result.cleanup.sections.first(where: { $0.id == .logs }))
        XCTAssertEqual(entries.count, report.items.count)
        XCTAssertEqual(Set(entries.map(\.url)), Set(report.items.map(\.url)))
        XCTAssertEqual(pages.reduce(0) { $0 + $1.bytes }, report.bytes)
        let browsers = BrowserStorage(home: home)
        var picks = Dictionary(uniqueKeysWithValues: pages.compactMap { $0.items.first }.map { ($0.url, $0.bytes) })
        XCTAssertEqual(try result.retainedPreviewPicks(picks, from: pages, browsers: browsers) { _ in false }, picks)
        let changed = try XCTUnwrap(pages.last?.items.first)
        try Data("replacement".utf8).write(to: changed.url, options: .atomic)
        let retained = try result.retainedPreviewPicks(picks, from: pages, browsers: browsers) { _ in false }
        picks.removeValue(forKey: changed.url)
        XCTAssertEqual(retained, picks)
    }

    func testStoppedReviewRechecksMarksAndKeepersWithCurrentExclusions() async throws {
        let home = try prepare()
        try FileManager.default.createDirectory(at: home.appending(path: "Library/Application Support"), withIntermediateDirectories: true)
        let logs = ["kept", "changed", "ignored"].map { home.appending(path: "Library/Logs/\($0).log") }
        func writeOld(_ file: URL) throws {
            try Data(repeating: 9, count: 4096).write(to: file, options: .atomic)
            try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1)], ofItemAtPath: file.path)
        }
        try logs.forEach(writeOld)
        var options = CareOptions(includeIntegrity: false)
        options.excluded = CareOptions.standard.subtracting([.cleanup, .duplicates])
        let pages = OSAllocatedUnfairLock(initialState: [SmartCleanup.Section]())
        _ = try await Self.scan(home, options: options, preview: {
            if case .review(let page) = $0 { pages.withLock { $0.append(page) } }
        })
        let sections = pages.withLock { $0 }
        let keeper = try XCTUnwrap(sections.flatMap(\.items).compactMap(\.keeper).first)
        let marks = Dictionary(uniqueKeysWithValues: sections.flatMap(\.items).map { ($0.url, $0.bytes) })
        let position = CareDraft.Position(category: .logs, search: "kept", sort: "size", anchor: logs[0])
        let stopped = CareDraft.Stopped(position: position, picks: marks, sections: sections)
        XCTAssertEqual(stopped.position, position)
        XCTAssertEqual(stopped.count, 4)
        let browsers = BrowserStorage(home: home)
        var scanner = CoveCore.Scanner(home: home)
        let current = try await Self.scan(home, options: options)
        XCTAssertEqual(try stopped.resume(using: scanner, report: current, browsers: browsers) { _ in false }.picks, marks)
        let checkpoint = try await stopped.save(using: scanner, options: options, replacing: nil)
        let reopened = try await CoveCore.Scanner(home: home).careDraft()
        XCTAssertEqual(reopened?.position, position)
        XCTAssertEqual(reopened?.count, 4)
        try await scanner.forgetCareDraft(checkpoint)
        // Same paths, contents and lengths, but replacement files must lose their marks.
        try writeOld(logs[1])
        try Data(repeating: 123, count: 4096).write(to: keeper.url, options: .atomic)
        scanner.ignored = IgnoreList(paths: [logs[2].path])
        XCTAssertThrowsError(try stopped.resume(using: scanner, report: current, browsers: browsers) { _ in false })
        let updated = try await Self.scan(home, options: options, ignoring: scanner.ignored)
        let valid = try stopped.resume(using: scanner, report: updated, browsers: browsers) { _ in false }
        XCTAssertEqual(valid.picks, [logs[0]: try XCTUnwrap(marks[logs[0]])])
        XCTAssertTrue(valid.notice.contains("Cleared 3"))
        let saved = try await scanner.careDraft()
        XCTAssertNil(saved)
    }

    func testEarlyInstallerAndExactCopiesRecheckTransferAndRetainedCopy() async throws {
        let home = try prepare()
        let downloads = home.appending(path: "Downloads", directoryHint: .isDirectory)
        let other = home.appending(path: "More", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        let installer = downloads.appending(path: "Ready.pkg")
        for path in [installer, downloads.appending(path: "Match.pkg"), downloads.appending(path: "Match.dmg")] {
            try Data(repeating: path == installer ? 45 : 19, count: 4096).write(to: path)
            try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1)], ofItemAtPath: path.path)
        }
        let preferred = other.appending(path: "Preferred")
        try Data(repeating: 123, count: 4096).write(to: preferred)
        var options = CareOptions(includeIntegrity: false, fileFolders: [downloads, other], copySelection: .preferred(other))
        options.excluded = CareOptions.standard.subtracting([.cleanup, .duplicates])
        let reviews = OSAllocatedUnfairLock(initialState: [SmartCleanup.Section]())
        let result = try await Self.scan(home, options: options, preview: {
            if case .review(let section) = $0 { reviews.withLock { $0.append(section) } }
        })
        let sections = reviews.withLock { $0 }
        XCTAssertEqual(sections.map(\.id), [.installers, .personalCopies])
        let installers = try XCTUnwrap(sections.first)
        XCTAssertEqual(installers.items.map(\.url), [installer])
        let copies = try XCTUnwrap(sections.last)
        XCTAssertEqual(copies.items.count, 2)
        XCTAssertTrue(copies.items.allSatisfy { $0.keeper?.url == preferred && $0.url != preferred })
        let picks = Dictionary(uniqueKeysWithValues: sections.flatMap(\.items).map { ($0.url, $0.bytes) })
        let browsers = BrowserStorage(home: home)
        func checked(_ ignored: IgnoreList = .init()) throws -> [URL: Int64] {
            try CareReport.recheckPreview(picks, sections: sections, home: home, ignored: ignored, browsers: browsers) { _ in false }
        }
        XCTAssertEqual(try checked(), picks)
        XCTAssertEqual(try result.retainedPreviewPicks(picks, from: sections, browsers: browsers) { _ in false }, picks)
        XCTAssertEqual(Set(try checked(IgnoreList(paths: [preferred.path])).keys), [installer])
        let transfer = preferred.appendingPathExtension("aria2")
        try Data().write(to: transfer)
        XCTAssertEqual(Set(try checked().keys), [installer])
        XCTAssertEqual(Set(try result.retainedPreviewPicks(picks, from: sections, browsers: browsers) { _ in false }.keys), [installer])
        try FileManager.default.removeItem(at: transfer)
        try Data().write(to: installer.appendingPathExtension("aria2"))
        XCTAssertEqual(Set(try checked().keys), Set(copies.items.map(\.url)))
        try Data(repeating: 123, count: 4096).write(to: preferred, options: .atomic)
        XCTAssertTrue(try checked().isEmpty)
        XCTAssertTrue(try result.retainedPreviewPicks(picks, from: sections, browsers: browsers) { _ in false }.isEmpty)
    }

    func testEarlyXcodeReviewNeedsIdleBuildAndUnchangedFolder() async throws {
        let home = try prepare()
        let cache = home.appending(path: "Library/Developer/Xcode/DerivedData/ModuleCache.noindex", directoryHint: .isDirectory)
        let file = cache.appending(path: "artifact")
        try FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true)
        try Data(repeating: 7, count: 4096).write(to: file)
        for url in [file, cache] {
            try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1)], ofItemAtPath: url.path)
        }
        var options = CareOptions(includeIntegrity: false)
        options.excluded = CareOptions.standard.subtracting([.developer])
        let busy = try await Self.scan(home, options: options, xcodeIsBusy: { true }, preview: {
            if case .review = $0 { XCTFail("Busy developer output was shown") }
        })
        XCTAssertTrue(busy.cleanup.sections.isEmpty)
        let reviews = OSAllocatedUnfairLock(initialState: [SmartCleanup.Section]())
        let result = try await Self.scan(home, options: options, xcodeIsBusy: { false }, preview: {
            if case .review(let section) = $0 { reviews.withLock { $0.append(section) } }
        })
        let sections = reviews.withLock { $0 }
        XCTAssertEqual(sections.map(\.id), [.xcode])
        let item = try XCTUnwrap(sections.first?.items.first)
        let draft = [item.url: item.bytes]
        func checked(busy: Bool) throws -> [URL: Int64] {
            try result.retainedPreviewPicks(draft, from: sections, browsers: BrowserStorage(home: home), xcodeIsBusy: { busy }) { _ in false }
        }
        XCTAssertEqual(try checked(busy: false), draft)
        XCTAssertTrue(try checked(busy: true).isEmpty)
        try Data(repeating: 6, count: 4096).write(to: file)
        XCTAssertTrue(try checked(busy: false).isEmpty)
    }

    func testBuildStartingDuringResumeClearsAllXcodePages() async throws {
        let home = try prepare()
        let root = home.appending(path: "Library/Developer/Xcode/DerivedData")
        let size = SmartCleanup.Section.pageSize
        for i in 0...size {
            let project = root.appending(path: "Example-\(i)")
            let output = project.appending(path: "Logs")
            try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
            try Data().write(to: project.appending(path: "info.plist"))
            let file = output.appending(path: "build.log")
            try Data(repeating: 42, count: 4096).write(to: file)
            for url in [file, output] {
                try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1)], ofItemAtPath: url.path)
            }
        }
        var options = CareOptions(includeIntegrity: false)
        options.excluded = CareOptions.standard.subtracting([.developer])
        let pages = OSAllocatedUnfairLock(initialState: [SmartCleanup.Section]())
        _ = try await Self.scan(home, options: options, xcodeIsBusy: { false }, preview: {
            if case .review(let page) = $0 { pages.withLock { $0.append(page) } }
        })
        let sections = pages.withLock { $0 }
        XCTAssertEqual(sections.map { $0.items.count }, [size, 1])
        let draft = Dictionary(uniqueKeysWithValues: sections.flatMap(\.items).map { ($0.url, $0.bytes) })
        var probes = 0
        let retained = try CareReport.recheckPreview(draft, sections: sections, home: home,
            ignored: .init(), browsers: BrowserStorage(home: home), xcodeIsBusy: { probes += 1; return probes > 1 }) { _ in false }
        XCTAssertTrue(retained.isEmpty)
        XCTAssertEqual(probes, 2)
    }

    func testQuickAndRetryNeverStageEarlyChoicesAndDeepCancellationDiscardsReview() async throws {
        let home = try prepare()
        let noReview: @Sendable (ScanPreview) -> Void = {
            if case .review = $0 { XCTFail("Unexpected early review") }
        }
        let quick = try await Self.scan(home, options: .quick, preview: noReview)
        XCTAssertEqual(Set(quick.checks.map(\.id)), CareOptions.quick.enabledChecks)
        let deep = try await Self.scan(home)
        _ = try await Self.scan(home, retry: (deep, .browser), preview: noReview)
        let task = Task {
            try await Self.scan(home, preview: {
                if case .review = $0 { withUnsafeCurrentTask { $0?.cancel() } }
            })
        }
        do { _ = try await task.value; XCTFail("Cancelled early review returned a report") }
        catch is CancellationError {}
    }

    func testCancellationAtFirstCompletedCheckReturnsNoReview() async throws {
        let home = try prepare()
        let job = Task {
            try await Self.scan(home, preview: { _ in withUnsafeCurrentTask { $0?.cancel() } })
        }
        do { _ = try await job.value; XCTFail("Cancelled checks must not produce a plan") }
        catch is CancellationError {}
    }

    func testOfflineChecksAndReviewFlags() async throws {
        let home = try prepare()
        let care = try await Self.scan(home)
        XCTAssertEqual(care.checks.map(\.id), CareTool.allCases)
        XCTAssertEqual(Set(care.checks.map(\.category)), Set(CareCategory.allCases))
        let checks = Dictionary(uniqueKeysWithValues: care.checks.map { ($0.id, $0) })
        XCTAssertNil(care.updates)
        XCTAssertNil(care.mail)
        XCTAssertEqual(checks[.malware]?.status, .off)
        XCTAssertEqual(checks[.similar]?.status, .off)
        XCTAssertEqual(checks[.updates]?.status, .off)
        XCTAssertEqual(checks[.mail]?.status, .off)
        XCTAssertEqual(checks[.trash]?.status, .off)
        XCTAssertEqual(checks[.browser]?.count, 1)
        XCTAssertEqual(checks[.integrity]?.count, 1)
        XCTAssertEqual(care.startupFlags.map(\.label), ["org.example.missing"])
        XCTAssertEqual(checks[.agents]?.count, 1)
        XCTAssertEqual(checks[.duplicates]?.count, 1)
        XCTAssertEqual(checks[.duplicates]?.bytes, care.smart.suggestedBytes)
        XCTAssertEqual(care.smart.suggestedFileCount, 1)
        XCTAssertFalse(care.isPartial)
        XCTAssertTrue(FileManager.default.fileExists(atPath: home.appending(path: "Downloads/B").path))
    }

    func testCoverageOnlyReportsConfirmedPermissionFailures() async throws {
        let home = try prepare()
        let blocked = home.appending(path: "Locked", directoryHint: .isDirectory)
        let ignored = home.appending(path: "Private", directoryHint: .isDirectory)
        let missing = home.appending(path: "Missing", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: blocked, withIntermediateDirectories: false)
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: blocked.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: blocked.path) }
        try XCTSkipIf(getuid() == 0, "Root can open mode-000 folders.")
        let options = CareOptions(fileFolders: [blocked, ignored, missing])
        let result = try await Self.scan(home, options: options, ignoring: IgnoreList(paths: [ignored.path]))
        let coverage = Dictionary(uniqueKeysWithValues: result.smart.coverage.map { ($0.id, $0) })
        XCTAssertEqual(coverage[blocked]?.accessDenied, 1)
        XCTAssertEqual(coverage[ignored]?.status, "Ignored")
        XCTAssertEqual(coverage[ignored]?.accessDenied, 0)
        XCTAssertEqual(coverage[missing]?.accessDenied, 0)
    }

    func testSelectedScopesDistinguishPartialUnavailableAndDisabled() async throws {
        let home = try prepare()
        let blocked = home.appending(path: "Library", directoryHint: .isDirectory)
        let downloads = home.appending(path: "Downloads", directoryHint: .isDirectory)
        for (roots, status) in [([downloads, blocked], CareStatus.partial), ([blocked], .unavailable), ([], .off)] {
            let care = try await Self.scan(home, options: .init(fileFolders: roots, includeSimilar: true))
            XCTAssertEqual(Set(care.checks.filter { $0.status != .off }.map(\.id)), care.options.enabledChecks)
            for tool in [CareTool.files, .duplicates, .similar] {
                XCTAssertEqual(care.checks.first { $0.id == tool }?.status, status)
            }
            XCTAssertEqual(care.smart.isPartial, !roots.isEmpty)
            XCTAssertEqual(care.smart.coverage.count, roots.count)
            XCTAssertEqual(care.smart.files?.roots, roots.count == 2 ? [downloads] : nil)
            XCTAssertFalse(care.cleanup.sections.contains { $0.id == .copies })
        }
    }

    func testOptionalChecksDistinguishUnavailableSkippedAndOff() async throws {
        let home = try prepare()
        let options = CareOptions(includeMail: true, includeUpdates: true, includeIntegrity: false, includeMalware: true)
        let care = try await Self.scan(home, options: options, catalog: AppCatalog { throw URLError(.notConnectedToInternet) },
                                       running: ["com.apple.mail", "com.google.Chrome"])
        let checks = Dictionary(uniqueKeysWithValues: care.checks.map { ($0.id, $0) })
        XCTAssertTrue(care.isPartial)
        XCTAssertEqual(checks[.updates]?.status, .unavailable)
        XCTAssertEqual(checks[.integrity]?.status, .off)
        XCTAssertEqual(checks[.malware]?.status, .unavailable)
        XCTAssertEqual(checks[.mail]?.status, .unavailable)
        XCTAssertEqual(checks[.browser]?.status, .partial)
        XCTAssertEqual(checks[.browser]?.count, 0)
        XCTAssertEqual(checks[.duplicates]?.status, .complete)
    }

    func testAppChecksShareReadOnlyScopeAndRespectIgnoredTrees() async throws {
        let home = try prepare()
        let root = home.appending(path: "Apps", directoryHint: .isDirectory)
        let original = root.appending(path: "Example.app", directoryHint: .isDirectory)
        let vendor = root.appending(path: "Vendor", directoryHint: .isDirectory)
        let nested = vendor.appending(path: "Example.app", directoryHint: .isDirectory)
        let broken = root.appending(path: "Unreadable.app", directoryHint: .isDirectory)
        let fm = FileManager.default
        try fm.createDirectory(at: vendor, withIntermediateDirectories: true)
        try fm.createDirectory(at: broken, withIntermediateDirectories: true)
        try fm.copyItem(at: original, to: nested)
        let catalog = AppCatalog { Data("[{}]".utf8) }
        let options = CareOptions(includeUpdates: true)
        let rules = IgnoreList(paths: [original.path])
        let care = try await Self.scan(home, options: options, catalog: catalog, ignoring: rules)
        XCTAssertEqual(care.integrity?.rows.map(\.id), [nested])
        XCTAssertEqual(care.updates?.rows.map(\.id), [nested])
        for details in [care.integrity?.inventory, care.updates?.inventory, care.usageInventory] {
            let coverage = try XCTUnwrap(details)
            XCTAssertEqual(coverage.excluded.map(\.url), [original])
            XCTAssertEqual(coverage.readOnly.map(\.url), [nested])
            XCTAssertEqual(coverage.issues.map(\.url), [broken])
        }
        let local = try await Self.scan(home, options: options, retry: (care, .integrity), ignoring: rules)
        XCTAssertEqual(local.updates?.date, care.updates?.date)
        XCTAssertEqual(local.integrity?.rows.map(\.id), [nested])
    }

    func testChangedBinaryInvalidatesEarlierSmartCareChecks() async throws {
        let home = try prepare()
        let app = home.appending(path: "Apps/Example.app", directoryHint: .isDirectory)
        let catalog = AppCatalog {
            let exe = app.appending(path: "Contents/MacOS/Example")
            try Data("new copy".utf8).write(to: exe, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: exe.path)
            return Data("[{}]".utf8)
        }
        let care = try await Self.scan(home, options: CareOptions(includeUpdates: true), catalog: catalog)
        XCTAssertEqual(care.integrity?.rows.first?.status, .unavailable)
        XCTAssertEqual(care.updates?.inventory.issues.map(\.url), [app])
        XCTAssertEqual(care.usageInventory?.issues.map(\.url), [app])
        XCTAssertTrue(care.isPartial)
    }

    func testOptInUpdateAndExclusionsStayIndependent() async throws {
        let home = try prepare()
        let catalog = AppCatalog {
            Data(#"""
            [{"token":"rectangle","tap":"homebrew/cask","disabled":false,"deprecated":false,"version":"2",
              "artifacts":[{"app":["Example.app"]},{"zap":[{"trash":["~/Library/Preferences/org.example.App.plist"]}]}]}]
            """#.utf8)
        }
        let ignored = IgnoreList(paths: ["Downloads", "Library/Caches/Google"].map { home.appending(path: $0).path })
        let care = try await Self.scan(home, options: CareOptions(includeUpdates: true), catalog: catalog, ignoring: ignored)
        let checks = Dictionary(uniqueKeysWithValues: care.checks.map { ($0.id, $0) })
        XCTAssertEqual(checks[.updates]?.count, 1)
        XCTAssertNil(care.updates?.rows.first?.upgrade)
        let versions = try XCTUnwrap(care.updates)
        XCTAssertEqual(versions.rows.first?.app.declaresSparkle, true)
        XCTAssertEqual(versions.rows.first?.releaseNotes?.host, "github.com")
        XCTAssertEqual(CareCheck.updates(versions.excluding(["org.example.app"]), enabled: true).count, 0)
        XCTAssertEqual(checks[.browser]?.count, 0)
        XCTAssertEqual(checks[.files]?.status, .unavailable)
        XCTAssertEqual(checks[.duplicates]?.status, .unavailable)
        XCTAssertTrue(care.isPartial)
    }

    func testCancellationDoesNotReturnPartialResults() async throws {
        let home = try prepare()
        let job = Task {
            try await Self.scan(home, progress: { phase, _ in
                if phase == CareTool.integrity.rawValue { withUnsafeCurrentTask { $0?.cancel() } }
            })
        }
        do { _ = try await job.value; XCTFail("Cancelled scan returned a report") }
        catch is CancellationError {}
    }

    func testBrowserRetryPreservesUnrelatedChecksAndDropsReplacedCache() async throws {
        let home = try prepare()
        let options = CareOptions(includeUpdates: true)
        let original = try await Self.scan(home, options: options, catalog: AppCatalog { throw URLError(.notConnectedToInternet) },
                                           running: ["com.google.Chrome"])
        XCTAssertEqual(original.checks.first { $0.id == .browser }?.status, .partial)
        let copy = try XCTUnwrap(original.cleanup.sections.first { $0.id == .copies }?.items.first)
        let retry = try await Self.scan(home, options: options, retry: (original, .browser), progress: { phase, _ in
            XCTAssertEqual(phase, CareTool.browser.rawValue)
        })
        XCTAssertEqual(retry.date, original.date)
        XCTAssertEqual(retry.smart.files?.date, original.smart.files?.date)
        XCTAssertEqual(retry.checks.filter { $0.checkedAt != nil }.map(\.id), [.browser])
        XCTAssertEqual(retry.checks.first { $0.id == .browser }?.status, .complete)
        XCTAssertEqual(retry.checks.first { $0.id == .updates }?.status, .unavailable)
        let cache = try XCTUnwrap(retry.cleanup.sections.first { $0.id == .browser }?.items.first)
        let picks = [copy.url: copy.bytes, cache.url: cache.bytes]
        XCTAssertEqual(retry.retainedPicks(picks, from: original), [copy.url: copy.bytes])

        try Data(repeating: 49, count: 4096).write(to: cache.url.appending(path: "item"), options: .atomic)
        let refreshed = try await Self.scan(home, options: options, retry: (retry, .browser))
        XCTAssertEqual(refreshed.cleanup.sections.first { $0.id == .browser }?.items.first?.bytes, cache.bytes)
        XCTAssertEqual(refreshed.retainedPicks(picks, from: retry), [copy.url: copy.bytes])
    }

    func testFileRetryRequiresSameCopyAndSameKeeperEvenAtSamePathAndSize() async throws {
        let home = try prepare()
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-600)],
                                              ofItemAtPath: home.appending(path: "Downloads/A").path)
        let original = try await Self.scan(home)
        let copy = try XCTUnwrap(original.cleanup.sections.first { $0.id == .copies }?.items.first)
        let keeper = try XCTUnwrap(copy.keeper)
        let picks = [copy.url: copy.bytes]
        var current = try await Self.scan(home, retry: (original, .duplicates))
        XCTAssertEqual(current.checks.filter { $0.checkedAt != nil }.map(\.id), [.files, .duplicates])
        XCTAssertEqual(current.retainedPicks(picks, from: original), picks)
        XCTAssertTrue(current.retainedPicks([copy.url: copy.bytes, keeper.url: keeper.allocated], from: original).isEmpty)

        for file in [keeper, try XCTUnwrap(copy.previewFile)] {
            try Data(repeating: 123, count: 4096).write(to: file.url, options: .atomic)
            try FileManager.default.setAttributes([.modificationDate: file.modified], ofItemAtPath: file.url.path)
            let updated = try await Self.scan(home, retry: (current, .files))
            let fresh = try XCTUnwrap(updated.cleanup.sections.first { $0.id == .copies }?.items.first)
            XCTAssertEqual(fresh.url, copy.url)
            XCTAssertEqual(fresh.bytes, copy.bytes)
            XCTAssertEqual(fresh.keeper?.url, keeper.url)
            XCTAssertTrue(updated.retainedPicks(picks, from: current).isEmpty)
            current = updated
        }
    }

    func testFileRetryReplacesMissingInventoryAndRefreshesDependentChecksTogether() async throws {
        let home = try prepare()
        let downloads = home.appending(path: "Downloads", directoryHint: .isDirectory)
        let hidden = home.appending(path: "Other", directoryHint: .isDirectory)
        try Data(repeating: 65, count: 4096).write(to: downloads.appending(path: "Unused.pkg.crdownload"))
        var options = CareOptions(fileFolders: [downloads], includeSimilar: true)
        options.includeAdvanced = true
        let advanced = AdvancedStorage(home: home, now: { Date().addingTimeInterval(45 * 86_400) })
        let original = try await Self.scan(home, options: options, advanced: advanced)
        let copy = try XCTUnwrap(original.cleanup.sections.first { $0.id == .copies }?.items.first)
        XCTAssertEqual(original.checks.first { $0.id == .advanced }?.count, 1)

        try FileManager.default.moveItem(at: downloads, to: hidden)
        let missing = try await Self.scan(home, options: options, retry: (original, .similar), advanced: advanced)
        XCTAssertNil(missing.smart.files)
        XCTAssertNil(missing.smart.duplicates)
        XCTAssertNil(missing.smart.similar)
        XCTAssertEqual(missing.smart.coverage.first?.accessDenied, 0)
        XCTAssertNil(missing.cleanup.plan(selecting: [copy.url]))
        XCTAssertTrue(missing.retainedPicks([copy.url: copy.bytes], from: original).isEmpty)
        XCTAssertEqual(missing.checks.first { $0.id == .advanced }?.count, 0)
        XCTAssertEqual(missing.checks.first { $0.id == .files }?.status, .unavailable)

        try FileManager.default.moveItem(at: hidden, to: downloads)
        let restored = try await Self.scan(home, options: options, retry: (missing, .files), advanced: advanced)
        XCTAssertEqual(restored.checks.filter { $0.checkedAt != nil }.map(\.id), [.advanced, .files, .duplicates, .similar])
        XCTAssertEqual(restored.checks.first { $0.id == .advanced }?.count, 1)
        XCTAssertEqual(restored.checks.first { $0.id == .files }?.status, .complete)
        XCTAssertEqual(restored.smart.files?.roots, [downloads])
        XCTAssertNotNil(restored.cleanup.plan(selecting: [copy.url]))
    }

    func testAgentRetryRebuildsStartupWarningsAndPreservesEarlierRetries() async throws {
        let home = try prepare()
        let original = try await Self.scan(home)
        let prior = try await Self.scan(home, retry: (original, .developer))
        try FileManager.default.removeItem(at: home.appending(path: "Library/LaunchAgents/org.example.missing.plist"))
        let updated = try await Self.scan(home, retry: (prior, .agents))
        XCTAssertEqual(updated.checks.map(\.id), CareTool.allCases)
        XCTAssertEqual(updated.checks.filter { $0.checkedAt != nil }.map(\.id), [.startup, .agents, .developer])
        XCTAssertEqual(updated.checks.last?.checkedAt, prior.checks.last?.checkedAt)
        XCTAssertTrue(updated.startupFlags.isEmpty)
        XCTAssertEqual(updated.checks.first { $0.id == .startup }?.count, 0)
        XCTAssertEqual(updated.checks.first { $0.id == .agents }?.count, 1)
    }

    func testRetryCannotEnableDisabledChecksOrChangeScopeAndHonorsCancellation() async throws {
        let home = try prepare()
        let original = try await Self.scan(home)
        for tool in [CareTool.updates, .mail, .similar, .advanced, .malware, .trash] {
            do {
                _ = try await Self.scan(home, retry: (original, tool))
                XCTFail("Retried a disabled check")
            } catch CareRetryError.disabled {}
        }
        do {
            _ = try await Self.scan(home, options: CareOptions(fileFolders: []), retry: (original, .files))
            XCTFail("Changed reviewed folders")
        } catch CareRetryError.settingsChanged {}
        do {
            _ = try await Self.scan(home, retry: (original, .files), ignoring: IgnoreList(paths: [home.appending(path: "Downloads").path]))
            XCTFail("Changed exclusions")
        } catch CareRetryError.settingsChanged {}
        let job = Task {
            try await Self.scan(home, retry: (original, .browser), progress: { _, _ in withUnsafeCurrentTask { $0?.cancel() } })
        }
        do { _ = try await job.value; XCTFail("Cancelled retry returned a report") }
        catch is CancellationError {}
    }

    func testAdvancedIsManualRespectsFolderScopeAndRechecksTheSelection() async throws {
        let home = try prepare()
        let path = home.appending(path: "Downloads/Unused.pkg.crdownload")
        try Data(repeating: 65, count: 4096).write(to: path)
        let old = AdvancedStorage(home: home, now: { Date().addingTimeInterval(45 * 86_400) })
        let baseline = try await Self.scan(home, advanced: old)
        XCTAssertEqual(baseline.checks.first(where: { $0.id == .advanced })?.status, .off)
        var options = CareOptions(fileFolders: [])
        options.includeAdvanced = true
        let excluded = try await Self.scan(home, options: options, advanced: old)
        XCTAssertNil(excluded.cleanup.plan(selecting: [path]))
        options.fileFolders = nil
        let included = try await Self.scan(home, options: options, advanced: old)
        XCTAssertEqual(included.checks.first(where: { $0.id == .advanced })?.count, 1)
        let plan = try XCTUnwrap(included.cleanup.plan(selecting: [path]))
        XCTAssertEqual(plan.sections.map(\.id), [.advanced])
        let section = try XCTUnwrap(plan.sections.first)
        let insight = section.insight(for: try XCTUnwrap(section.items.first))
        XCTAssertEqual(insight.source, AdvancedStorage.Kind.installer.rawValue)
        XCTAssertEqual(insight.recovery, .receipt)
        XCTAssertFalse(SmartCleanup.Category.advanced.recommended)
        try Data("New download".utf8).write(to: path, options: .atomic)
        let result = plan.execute(ignoring: .init(), browsers: BrowserStorage(home: home), xcode: XcodeStorage(home: home),
            mail: MailDownloads(home: home), isRunning: { _ in false }, xcodeIsBusy: { false }, shouldStop: { false },
            progress: { _, _ in }, moveFile: { _ in XCTFail("Changed file"); return nil }, moveFolder: { _ in XCTFail("Folder"); return nil })
        XCTAssertEqual(result.map(\.failed), [true])
    }

    func testTrashIsMeasuredSeparatelyAndCannotEnterSmartCleanup() async throws {
        let home = try prepare()
        let bin = home.appending(path: ".Trash")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: false)
        let item = bin.appending(path: "discard.txt")
        try Data(repeating: 45, count: 16_384).write(to: item)
        var options = CareOptions()
        options.includeTrash = true
        let report = try await Self.scan(home, options: options)
        let check = try XCTUnwrap(report.checks.first { $0.id == .trash })
        XCTAssertEqual(check.count, 1)
        XCTAssertEqual(check.bytes, FileItem.capture(item)?.allocated)
        XCTAssertNil(report.cleanup.plan(selecting: [item]))
        XCTAssertTrue(FileManager.default.fileExists(atPath: item.path))
    }

    func testUnknownAndDisabledLaunchSettingsAreNeverCountedAsEnabled() async throws {
        let home = try prepare()
        for (label, disabled) in [("org.example.unknown", "yes" as Any), ("org.example.disabled", true as Any)] {
            let item: [String: Any] = ["Label": label, "Disabled": disabled, "Program": home.appending(path: "missing").path]
            let data = try PropertyListSerialization.data(fromPropertyList: item, format: .binary, options: 0)
            try data.write(to: home.appending(path: "Library/LaunchAgents/\(label).plist"))
        }
        let care = try await Self.scan(home)
        XCTAssertEqual(care.startupFlags.map(\.label), ["org.example.missing"])
        XCTAssertEqual(care.checks.first { $0.id == .agents }?.count, 1)
        XCTAssertEqual(care.checks.first { $0.id == .startup }?.status, .partial)
    }

    func testRunningRetryRefreshesContextAndOtherRetriesRetainIt() async throws {
        let home = try prepare()
        let initial = try await Self.scan(home, processContext: { .init(pressure: .normal, systemCPU: 0.12) })
        let browser = try await Self.scan(home, retry: (initial, .browser), processContext: {
            XCTFail("Unrelated retry must not sample processes")
            return .init()
        })
        XCTAssertEqual(browser.performance.date, initial.performance.date)
        XCTAssertEqual(browser.performance.systemCPU, 0.12)
        let updated = try await Self.scan(home, retry: (browser, .running), processContext: {
            .init(pressure: .warning, systemCPU: 0.9)
        })
        XCTAssertEqual(updated.performance.pressure, .warning)
        XCTAssertEqual(updated.performance.systemCPU, 0.9)
        XCTAssertEqual(updated.date, initial.date)
        XCTAssertEqual(updated.checks.filter { $0.id == .running }.count, 1)
    }

    func testHeavyAppThresholdsRequireComparableCPUSamples() {
        func review(_ ticks: UInt64, memory: Int64 = 0, start: UInt64 = 1, helper: Int64? = nil) -> CareApp? {
            let apps: ProcessReport.Applications = [123: ("Editor", "/Applications/Editor.app")]
            let old = AppUsage(pid: 123, startSeconds: 1, startMicros: 1, sampled: 100, busy: 100, residentBytes: 0)
            let first = ProcessReport(apps: apps, samples: [123: old], previous: nil, date: .now) { _ in nil }
            let main = AppUsage(pid: 123, startSeconds: start, startMicros: 1, sampled: 200, busy: ticks, residentBytes: memory)
            var samples = [main.pid: main]
            if let helper {
                samples[124] = AppUsage(pid: 124, startSeconds: 2, startMicros: 1, sampled: 200,
                                        busy: 0, residentBytes: helper, parent: 123)
            }
            let report = ProcessReport(apps: apps, samples: samples, previous: first, date: first.date + 1) { _ in
                "/Applications/Editor.app/Contents/Helper"
            }
            return report.apps.first.flatMap(CareApp.review)
        }
        XCTAssertNil(review(179))
        XCTAssertNil(review(180, start: 2))
        XCTAssertEqual(review(180)?.cpu, 0.8)
        XCTAssertNotNil(review(101, memory: 1_073_741_824, start: 2))
        XCTAssertEqual(review(100, memory: 1_073_741_823, helper: 1)?.residentBytes, 1_073_741_824)
        XCTAssertEqual(CareCheck.running(CarePerformance(firstIncomplete: true)).status, .partial)
    }
}
