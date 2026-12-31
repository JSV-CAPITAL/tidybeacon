import Foundation

/// A reviewed Smart Scan run. Permanent deletion and quarantine have separate confirmations.
public struct CarePlan: Sendable {
    public let cleanup: SmartCleanup.Plan?
    public let goal: Int64?
    public let helpers: [StartupItem]
    public let refresh: Bool
    public let updates: UpdateQueue?
    public var count: Int {
        (cleanup?.count ?? 0) + helpers.count + (refresh ? 1 : 0) + (updates?.items.count ?? 0)
    }

    public var mixed: Bool {
        [cleanup != nil, !helpers.isEmpty, refresh, updates != nil].filter { $0 }.count > 1
    }

    public init?(cleanup: SmartCleanup.Plan?, helpers: [StartupItem], refresh: Bool, upgrades: [AppUpgrade], goal: Int64? = nil) {
        self.goal = cleanup != nil && (goal ?? 0) > 0 ? goal : nil
        self.cleanup = cleanup
        self.helpers = helpers
        self.refresh = refresh
        updates = UpdateQueue(upgrades)
        guard count > 0, updates != nil || upgrades.isEmpty,
              Set(helpers.map(\.id)).count == helpers.count,
              helpers.allSatisfy({ $0.source == .userAgent && $0.enabled == true &&
                  $0.blocked == nil && !$0.needsReview && $0.program != nil }) else { return nil }
    }

    public func conflicts(with ignored: IgnoreList) -> Bool {
        cleanup?.conflicts(with: ignored) == true || helpers.contains { ignored.overlaps($0.url) }
    }

    public func execute(ignoring ignored: IgnoreList, browsers: BrowserStorage, xcode: XcodeStorage, mail: MailDownloads,
                        startup: StartupItems, malware: MalwareScanner, brew: BrewUpdates,
                        isRunning: @Sendable (String) -> Bool, xcodeIsBusy: @Sendable () -> Bool,
                        quit: UpdateQueue.Quit? = nil, change: UpdateQueue.Change? = nil,
                        shouldStop: @Sendable () -> Bool, record: @Sendable (ActivityRecord) -> Void = { _ in },
                        progress: @Sendable (Int, String) -> Void) async -> [ActivityRecord] {
        guard !conflicts(with: ignored), !shouldStop() else { return [] }
        var results = [ActivityRecord]()
        if let cleanup {
            results = cleanup.clean(ignoring: ignored, browsers: browsers, xcode: xcode, mail: mail,
                                    isRunning: isRunning, xcodeIsBusy: xcodeIsBusy, shouldStop: shouldStop, record: record, progress: progress)
            guard results.count == cleanup.count else { return results }
        }
        for helper in helpers {
            if shouldStop() { return results }
            progress(results.count, "Disabling \(helper.label) at login")
            var problem: String?
            do { try startup.setEnabled(false, for: helper) } catch { problem = error.localizedDescription }
            let entry = ActivityRecord(.startupOff, title: helper.label, detail: helper.url.path, failure: problem)
            results.append(entry)
            record(entry)
        }
        if refresh && !shouldStop() {
            progress(results.count, "Refreshing ClamAV signatures")
            var problem: String?
            do { try malware.update() } catch { problem = error.localizedDescription }
            let entry = ActivityRecord(.definitions, title: "ClamAV signatures", failure: problem)
            results.append(entry)
            record(entry)
        }
        // An unconfirmed install must end the run. Homebrew already enforces that within its queue.
        if let updates, !shouldStop() {
            let offset = results.count
            results += await updates.install(using: brew, isRunning: isRunning, quit: quit, change: change, shouldStop: shouldStop, onResult: record) { index, name in
                progress(offset + index, "Checking and updating \(name)")
            }
        }
        return results
    }
}

public struct CareOutcome: Sendable {
    public let goal: Int64?
    private let baseline: StorageTrend.Point?
    public let moved: Int
    public let allocation: Int64?
    public let updated: Int
    public let maintained: Int
    public let failed: Int
    public let skipped: Int
    public let freeSpaceChange: Int64?
    public let freeBefore: Int64?
    public let freeAfter: Int64?
    public let outstanding: [String]
    public var completed: Int { moved + updated + maintained }

    public init(_ results: [ActivityRecord], planned: Int, before: StorageTrend.Point?, after: StorageTrend.Point?,
                outstanding: [String], goal: Int64? = nil) {
        self.goal = goal
        baseline = before
        let confirmed = results.filter { !$0.failed && $0.updateSkip == nil }
        let trash = confirmed.filter { $0.kind == .trash }
        moved = trash.count
        allocation = CleanupOutcome.total(trash.map(\.bytes))
        updated = confirmed.filter { $0.kind == .upgrade }.count
        maintained = confirmed.filter { $0.kind == .startupOff || $0.kind == .definitions }.count
        failed = results.lazy.filter { $0.failed && !$0.skipped }.count
        skipped = max(0, planned - results.count) + results.lazy.filter(\.skipped).count
        freeBefore = before?.free
        freeAfter = after?.free
        freeSpaceChange = CleanupOutcome.change(before: before, after: after)
        self.outstanding = outstanding
    }

    public func change(sinceRun current: StorageTrend.Point?) -> Int64? {
        CleanupOutcome.change(before: baseline, after: current)
    }
}


/// No executable requests, raw arguments or consent survive a restart.
public struct CareItinerary: Codable, Sendable {
    public enum State: String, Codable, Sendable {
        case pending = "Remaining", completed = "Completed", blocked = "Blocked", uncertain = "Uncertain"
    }
    public struct Step: Identifiable, Codable, Sendable {
        public let id: UUID
        public let title: String
        public let kind: ActivityRecord.Kind
        let path: URL?
        let stamp: Stamp?
        let program: Stamp?
        let offer: [String]
        public internal(set) var state = State.pending

        public func matches(_ item: StartupItem) -> Bool {
            kind == .startupOff && path == item.url && item.source == .userAgent &&
            stamp == item.stamp && program == item.executable && item.enabled == true &&
            item.blocked == nil && !item.needsReview && item.program != nil
        }

        public func matches(_ update: AppUpgrade) -> Bool {
            kind == .upgrade && update.appURL == path && offer == [update.id, update.installed, update.latest]
        }
    }

    public let date: Date
    public let batch: UUID?
    public let files: Int
    public internal(set) var steps: [Step]
    public internal(set) var moved = 0
    public internal(set) var blocked = 0
    public internal(set) var uncertain = 0
    private let before: StorageTrend.Point?
    public func change(_ reading: StorageTrend.Point?) -> Int64? {
        CleanupOutcome.change(before: before, after: reading)
    }

    init(_ plan: CarePlan, batch: UUID?, before: StorageTrend.Point?) {
        self.before = before
        self.batch = batch
        date = .now
        files = plan.cleanup?.count ?? 0
        steps = plan.helpers.map {
            Step(id: UUID(), title: "Disable at login · " + $0.label, kind: .startupOff, path: $0.url,
                 stamp: $0.stamp, program: $0.executable, offer: [])
        }
        if plan.refresh {
            steps.append(Step(id: UUID(), title: "Refresh ClamAV signatures", kind: .definitions,
                              path: nil, stamp: nil, program: nil, offer: []))
        }
        for app in plan.updates?.items ?? [] {
            steps.append(Step(id: UUID(), title: "Update " + app.name + " → " + app.latest, kind: .upgrade,
                              path: app.appURL, stamp: nil, program: nil, offer: [app.id, app.installed, app.latest]))
        }
    }
}
