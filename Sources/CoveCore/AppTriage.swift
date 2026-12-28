import CryptoKit
import Darwin
import Foundation

public struct AppTriage: Sendable {
    public enum Order: String, CaseIterable, Sendable {
        case name = "Name"
        case oldest = "Last used (oldest)"
        case largest = "App size"
        case footprint = "Total footprint"
    }

    public let apps: [InstalledApp]
    public let skipped: Int
    public fileprivate(set) var inventory = AppInventoryCoverage()
    public var protectedApps: [ProtectedApp] { inventory.protectedApps }
    public fileprivate(set) var lastUsed: [URL: Date]
    public fileprivate(set) var sizes: [URL: Int64]
    public fileprivate(set) var footprints: [URL: Int64]
    public fileprivate(set) var sources: [URL: String]
    public fileprivate(set) var cached = Set<URL>()
    public fileprivate(set) var processed = 0
    public fileprivate(set) var cacheUnavailable = false
    private let copies: [String: [InstalledApp]]
    public let older: Set<URL>

    fileprivate init(apps: [InstalledApp], skipped: Int, lastUsed: [URL: Date], sizes: [URL: Int64],
                     footprints: [URL: Int64], sources: [URL: String]) {
        self.apps = apps
        self.skipped = skipped
        self.lastUsed = lastUsed
        self.sizes = sizes
        self.footprints = footprints
        self.sources = sources
        copies = Dictionary(grouping: apps) { $0.bundleID.lowercased() }.filter { $0.value.count > 1 }
        var older = Set<URL>()
        for group in copies.values {
            guard let newest = group.compactMap({ AppVersion($0.version) }).max() else { continue }
            for app in group where AppVersion(app.version).map({ $0 < newest }) == true { older.insert(app.url) }
        }
        self.older = older
    }

    public func availableUpdates(in report: UpdateCheck?) -> [URL: UpdateRow] {
        guard let report else { return [:] }
        let installed = Dictionary(apps.map { ($0.url, $0) }, uniquingKeysWith: { first, _ in first })
        var results = [URL: UpdateRow]()
        for row in report.rows where row.available {
            if let app = installed[row.id], app.sameInstallation(as: row.app) { results[row.id] = row }
        }
        return results
    }

    public func copies(of app: InstalledApp) -> [InstalledApp] { copies[app.bundleID.lowercased()] ?? [] }

    public func matching(_ search: String, order: Order, inactiveOnly: Bool, running: Set<String>,
                         copiesOnly: Bool = false, on date: Date = .now) -> [InstalledApp] {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        var result = apps.filter { app in
            if copiesOnly && copies(of: app).isEmpty { return false }
            if inactiveOnly {
                guard !running.contains(app.bundleID), let last = lastUsed[app.url],
                      date.timeIntervalSince(last) >= 90 * 86_400 else { return false }
            }
            return query.isEmpty || app.name.localizedCaseInsensitiveContains(query)
                || app.bundleID.localizedCaseInsensitiveContains(query)
        }
        switch order {
        case .name: break // Applications.scan returns names in Finder order.
        case .oldest:
            func last(_ app: InstalledApp) -> Date {
                running.contains(app.bundleID) ? .distantFuture : lastUsed[app.url] ?? .distantFuture
            }
            result.sort { last($0) < last($1) }
        case .largest, .footprint:
            let counts = order == .footprint ? footprints : sizes
            result.sort { (counts[$0.url] ?? -1) > (counts[$1.url] ?? -1) }
        }
        return result
    }
}

extension InstalledApp {
    public func sameInstallation(as other: InstalledApp) -> Bool {
        url == other.url && bundleID == other.bundleID && version == other.version &&
            directoryStamp == other.directoryStamp && plistStamp == other.plistStamp && executableStamp == other.executableStamp
    }
}

// Rank by recent estimates only. Review always remeasures the selected apps and their data.
private struct BundleSize: Codable, Equatable {
    let bytes: Int64
    let date: Date

    static func key(_ app: InstalledApp) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let stamps = try encoder.encode([app.directoryStamp, app.plistStamp, app.executableStamp])
        return Data(SHA256.hash(data: stamps + Data(app.url.path.utf8)))
    }
}

extension Applications {
    public func triage(measure: Bool, ignoring ignored: IgnoreList) throws -> AppTriage {
        try triage(measure: measure, ignoring: ignored, lastUse: spotlightLastUse)
    }

    func usage(in snapshot: AppInventory, ignoring ignored: IgnoreList) throws -> AppTriage {
        try triage(measure: false, ignoring: ignored, snapshot: snapshot, lastUse: spotlightLastUse)
    }

    public func manager(measuring order: AppTriage.Order, ignoring ignored: IgnoreList,
                        brew: BrewUpdates? = nil, refresh: Bool = false, progress: ((AppTriage) -> Void)? = nil) throws -> AppTriage {
        try triage(measure: order == .largest || order == .footprint, ignoring: ignored,
                   manager: true, footprint: order == .footprint, brew: brew, refresh: refresh,
                   progress: progress, lastUse: spotlightLastUse)
    }

    func triage(measure: Bool, ignoring ignored: IgnoreList, snapshot: AppInventory? = nil,
                manager: Bool = false, footprint: Bool = false,
                brew: BrewUpdates? = nil, refresh: Bool = false, progress: ((AppTriage) -> Void)? = nil,
                lastUse: (URL) -> Date?) throws -> AppTriage {
        let inventory = try snapshot ?? self.inventory(ignoring: ignored)
        var result = AppTriage(apps: inventory.apps, skipped: inventory.skipped, lastUsed: [:], sizes: [:],
                               footprints: [:], sources: [:])
        result.inventory = inventory.coverage
        progress?(result)
        let file = SupportFile(home: home, filename: "AppSizes.json")
        let previous = manager ? try? file.read() : nil
        let saved = previous?.data.flatMap { try? JSONDecoder().decode([Data: BundleSize].self, from: $0) } ?? [:]
        var keep = [Data: BundleSize]()
        let now = Date.now
        let casks = (try? brew?.receiptPaths()) ?? []
        for app in inventory.apps {
            try Task.checkCancellation()
            guard !ignored.overlaps(app.url), let info = directoryInfo(app.url),
                  Stamp(info) == app.directoryStamp else { continue }
            if let date = lastUse(app.url), date.timeIntervalSince1970 > 0, date <= Date.now {
                result.lastUsed[app.url] = date
            }
            if manager {
                let receipt = app.url.appending(path: "Contents/_MASReceipt/receipt")
                if directoryInfo(receipt.deletingLastPathComponent()) != nil, let info = metadata(receipt),
                   info.st_mode & S_IFMT == S_IFREG, info.st_size > 0 {
                    result.sources[app.url] = "App Store receipt"
                } else if casks.contains(app.url) { result.sources[app.url] = "Homebrew receipt" }
                let key = try BundleSize.key(app)
                if !refresh, let prior = saved[key], prior.bytes >= 0, prior.date <= now,
                   now.timeIntervalSince(prior.date) < 86_400 {
                    result.sizes[app.url] = prior.bytes
                    result.cached.insert(app.url)
                    keep[key] = prior
                }
            }
        }
        if measure {
            progress?(result)
            var last = ContinuousClock.now
            for app in inventory.apps {
                try Task.checkCancellation()
                result.processed += 1
                guard !ignored.overlaps(app.url), let info = directoryInfo(app.url),
                      Stamp(info) == app.directoryStamp else { continue }
                if footprint, result.copies(of: app).isEmpty {
                    let item = try autoreleasepool { try self.measure(app, ignoring: ignored, bundleSize: result.sizes[app.url]) }
                    result.sizes[app.url] = item.bytes
                    result.footprints[app.url] = item.footprint
                } else if result.sizes[app.url] == nil {
                    result.sizes[app.url] = try autoreleasepool { try ToolItem.allocatedSize(app.url) }
                }
                if footprint, !result.copies(of: app).isEmpty {
                    result.footprints[app.url] = result.sizes[app.url]
                }
                if manager, !result.cached.contains(app.url), let size = result.sizes[app.url] {
                    keep[try BundleSize.key(app)] = BundleSize(bytes: size, date: now)
                }
                if ContinuousClock.now - last >= .milliseconds(120) {
                    progress?(result)
                    last = .now
                }
            }
        }
        try Task.checkCancellation()
        // An earlier row can change while Spotlight or size measurement is still running.
        var coverage = inventory.coverage
        let current = try inventory.apps.filter { app in
            try Task.checkCancellation()
            guard unchangedForReview(app) else {
                coverage.invalidate(app.url)
                result.lastUsed[app.url] = nil
                result.sizes[app.url] = nil
                result.footprints[app.url] = nil
                result.sources[app.url] = nil
                result.cached.remove(app.url)
                if manager { keep[try BundleSize.key(app)] = nil }
                return false
            }
            return true
        }
        if current.count != inventory.apps.count {
            var updated = AppTriage(apps: current, skipped: coverage.issues.count, lastUsed: result.lastUsed,
                                    sizes: result.sizes, footprints: result.footprints, sources: result.sources)
            updated.inventory = coverage
            updated.cached = result.cached
            updated.processed = min(result.processed, current.count)
            result = updated
        }
        if manager, keep != saved || previous?.data != nil && saved.isEmpty {
            do {
                guard let previous else { throw SupportFile.Failure.storage }
                if keep.isEmpty, let stamp = previous.stamp {
                    try file.forget(stamp)
                } else {
                    _ = try file.write(JSONEncoder().encode(keep), replacing: previous.stamp)
                }
            } catch { result.cacheUnavailable = true }
        }
        try Task.checkCancellation()
        return result
    }
}
