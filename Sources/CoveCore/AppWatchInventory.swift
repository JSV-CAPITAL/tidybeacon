import Darwin
import Foundation

/// A saved match is a lead only. Rebuild every review from the original installation and today's Trash.
public struct AppWatchInventory: Sendable {
    private static let week: TimeInterval = 7 * 86_400
    private static let maxApps = 512
    private static let maxReviews = 64
    private static let maxBytes = 1_048_576

    private struct Entry: Codable, Sendable {
        let id: UUID
        let root: Int
        let parent: Stamp
        let name: String
        let bundleID: String
        let directory, plist, executable: Stamp
        var date: Date
        var snoozedUntil: Date?

        func original(in apps: Applications) -> URL {
            apps.roots[root].appending(component: name, directoryHint: .isDirectory)
        }

        func valid(in apps: Applications) -> Bool {
            let identifier = bundleID.lowercased()
            return apps.roots.indices.contains(root) && name.lowercased().hasSuffix(".app") &&
                !name.hasPrefix(".") && !name.contains("/") && !name.utf8.contains(0) &&
                identifier != "org.diskcove.app" && identifier != "com.apple" && !identifier.hasPrefix("com.apple.") &&
                bundleID.wholeMatch(of: /[a-zA-Z0-9-]+(\.[a-zA-Z0-9-]+)+/) != nil &&
                (snoozedUntil ?? date) <= date + AppWatchInventory.week
        }
    }

    private struct Snapshot: Codable, Sendable {
        let version: Int
        var installed = [Entry]()
        var queued = [Entry]()
        var limited = false
    }

    private var snapshot = Snapshot(version: 1)
    private var roots = [Stamp?]()
    private var rules: IgnoreList?
    private var lastScan: Date?
    public private(set) var pending = [AppRemoval]()
    public private(set) var skipped = 0
    public var limited: Bool { snapshot.limited }
    public var snoozedCount: Int { snapshot.queued.filter { $0.snoozedUntil != nil }.count }

    public init() {}

    public init(saved: Data, apps: Applications) throws {
        guard saved.count <= Self.maxBytes else { throw CocoaError(.fileReadTooLarge) }
        let value = try PropertyListDecoder().decode(Snapshot.self, from: saved)
        let entries = value.installed + value.queued
        guard value.version == 1, value.installed.count <= Self.maxApps, value.queued.count <= Self.maxReviews,
              entries.allSatisfy({ $0.valid(in: apps) }), Set(entries.map(\.id)).count == entries.count,
              Set(entries.map(\.directory)).count == entries.count else { throw CocoaError(.fileReadCorruptFile) }
        snapshot = value
    }

    public func saved() throws -> Data {
        let data = try PropertyListEncoder().encode(snapshot)
        guard data.count <= Self.maxBytes else { throw CocoaError(.fileWriteOutOfSpace) }
        return data
    }

    public mutating func dismiss(_ removal: AppRemoval) {
        snapshot.queued.removeAll { $0.id == removal.id }
        pending.removeAll { $0.id == removal.id }
    }

    public mutating func snooze(_ removal: AppRemoval, now: Date = .now) {
        guard let i = snapshot.queued.firstIndex(where: { $0.id == removal.id }) else { return }
        snapshot.queued[i].snoozedUntil = min(now + 86_400, snapshot.queued[i].date + Self.week)
        pending.removeAll { $0.id == removal.id }
    }

    public mutating func resumeSnoozed() {
        for i in snapshot.queued.indices { snapshot.queued[i].snoozedUntil = nil }
    }

    public mutating func forgetInstallations(_ apps: [InstalledApp]) {
        let removed = Set(apps.map(\.directoryStamp))
        snapshot.installed.removeAll { removed.contains($0.directory) }
        lastScan = nil
    }

    // Prune even when permissions are missing. Never advance the baseline on a partial read.
    private mutating func prune(in apps: Applications, ignoring ignored: IgnoreList, now: Date) {
        func stale(_ entry: Entry) -> Bool {
            !(0..<Self.week).contains(now.timeIntervalSince(entry.date)) || !apps.roots.indices.contains(entry.root)
                || ignored.overlaps(entry.original(in: apps))
        }
        snapshot.installed.removeAll(where: stale)
        snapshot.queued.removeAll(where: stale)
        let remaining = Set(snapshot.queued.map(\.id))
        pending.removeAll { !remaining.contains($0.id) || ignored.overlaps($0.url) }
    }

    public mutating func refresh() { lastScan = nil }

    @discardableResult
    public mutating func poll(_ apps: Applications, ignoring ignored: IgnoreList, now: Date = .now) throws -> [AppRemoval] {
        prune(in: apps, ignoring: ignored, now: now)
        let stamps = apps.roots.map { directoryInfo($0).map(Stamp.init) }
        let rescan = stamps != roots || rules != ignored ||
            lastScan.map { !(0..<86_400).contains(now.timeIntervalSince($0)) } != false
        // Recheck known Trash paths without listing an entire bin every 20 seconds.
        if !rescan, pending.count + snoozedCount == snapshot.queued.count,
           !snapshot.queued.contains(where: { ($0.snoozedUntil ?? .distantFuture) <= now }),
           pending.allSatisfy({ $0.isCurrent(in: apps) }) { return [] }
        pending = []
        let current = rescan ? try apps.scan(in: apps.roots, ignoring: ignored) : AppInventory()
        // A bad sibling cannot prove a removal or prevent another exact match. Review still
        // requires the full ownership check, including hidden and malformed installations.
        guard !current.coverage.issues.contains(where: { issue in apps.roots.contains { $0.path == issue.url.path } })
        else { throw CocoaError(.fileReadNoPermission) }
        let prior = snapshot.queued + (rescan ? snapshot.installed : [])
        let candidates: [InstalledApp] = prior.compactMap { entry in
            guard let parent = directoryInfo(apps.roots[entry.root]), TrashRecovery.sameObject(entry.parent, parent)
            else { return nil }
            return .retryReference(url: entry.original(in: apps), bundleID: entry.bundleID,
                                   directory: entry.directory, plist: entry.plist, executable: entry.executable)
        }
        let matches = try apps.removals(since: candidates, current: current.apps, ignoring: ignored)
        guard stamps == apps.roots.map({ directoryInfo($0).map(Stamp.init) }) else { throw CocoaError(.fileReadUnknown) }
        try Task.checkCancellation()
        var queue = [Entry](), visible = [AppRemoval](), added = [AppRemoval]()
        var limited = rescan ? false : snapshot.limited
        for (i, var entry) in prior.enumerated() {
            guard let found = matches.first(where: { $0.app.directoryStamp == entry.directory }) else { continue }
            guard queue.count < Self.maxReviews else { limited = true; break }
            let new = i >= snapshot.queued.count
            if new { entry.date = now }
            if let until = entry.snoozedUntil, until <= now { entry.snoozedUntil = nil }
            queue.append(entry)
            if entry.snoozedUntil == nil {
                let removal = AppRemoval(app: found.app, url: found.url, id: entry.id)
                visible.append(removal)
                if new { added.append(removal) }
            }
        }
        if rescan {
            var baseline = [Entry]()
            for app in current.apps where app.blocked == nil {
                guard let root = apps.roots.firstIndex(where: { $0.path == app.url.deletingLastPathComponent().path }),
                      let parent = stamps[root], let executable = app.executableStamp else { continue }
                guard baseline.count < Self.maxApps else { limited = true; break }
                baseline.append(Entry(id: UUID(), root: root, parent: parent, name: app.url.lastPathComponent,
                                      bundleID: app.bundleID, directory: app.directoryStamp, plist: app.plistStamp,
                                      executable: executable, date: now))
            }
            snapshot.installed = baseline
            skipped = current.skipped
            roots = stamps
            rules = ignored
            lastScan = now
        }
        snapshot.queued = queue
        snapshot.limited = limited
        pending = visible
        return added
    }
}
