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
    public let lastUsed: [URL: Date]
    public let sizes: [URL: Int64]
    public let footprints: [URL: Int64]
    public let sources: [URL: String]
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

extension Applications {
    public func triage(measure: Bool, ignoring ignored: IgnoreList) throws -> AppTriage {
        try triage(measure: measure, ignoring: ignored, lastUse: spotlightLastUse)
    }

    public func manager(measuring order: AppTriage.Order, ignoring ignored: IgnoreList,
                        brew: BrewUpdates? = nil) throws -> AppTriage {
        try triage(measure: order == .largest || order == .footprint, ignoring: ignored,
                   manager: true, footprint: order == .footprint, brew: brew, lastUse: spotlightLastUse)
    }

    func triage(measure: Bool, ignoring ignored: IgnoreList, manager: Bool = false, footprint: Bool = false,
                brew: BrewUpdates? = nil, lastUse: (URL) -> Date?) throws -> AppTriage {
        let inventory = try manager ? managerInventory(ignoring: ignored) : scan()
        var dates = [URL: Date]()
        var sizes = [URL: Int64]()
        var footprints = [URL: Int64]()
        var sources = [URL: String]()
        let casks = (try? brew?.receiptPaths()) ?? []
        for app in inventory.apps {
            try Task.checkCancellation()
            guard !ignored.overlaps(app.url), let info = directoryInfo(app.url),
                  Stamp(info) == app.directoryStamp else { continue }
            if let date = lastUse(app.url), date.timeIntervalSince1970 > 0, date <= Date.now {
                dates[app.url] = date
            }
            if manager {
                let receipt = app.url.appending(path: "Contents/_MASReceipt/receipt")
                if directoryInfo(receipt.deletingLastPathComponent()) != nil, let info = metadata(receipt),
                   info.st_mode & S_IFMT == S_IFREG, info.st_size > 0 {
                    sources[app.url] = "App Store receipt"
                } else if casks.contains(app.url) { sources[app.url] = "Homebrew receipt" }
            }
            if footprint {
                let measured = try autoreleasepool { try self.measure(app, ignoring: ignored) }
                sizes[app.url] = measured.bytes
                footprints[app.url] = measured.footprint
            } else if measure {
                sizes[app.url] = try autoreleasepool { try ToolItem.allocatedSize(app.url) }
            }
        }
        try Task.checkCancellation()
        return AppTriage(apps: inventory.apps, skipped: inventory.skipped, lastUsed: dates, sizes: sizes,
                         footprints: footprints, sources: sources)
    }
}
