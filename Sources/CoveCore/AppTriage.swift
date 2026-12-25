import CoreServices
import Foundation

public struct AppTriage: Sendable {
    public enum Order: String, CaseIterable, Sendable {
        case name = "Name"
        case oldest = "Last used (oldest)"
        case largest = "Largest"
    }

    public let apps: [InstalledApp]
    public let skipped: Int
    public let lastUsed: [URL: Date]
    public let sizes: [URL: Int64]

    public func matching(_ search: String, order: Order, inactiveOnly: Bool, running: Set<String>,
                         on date: Date = .now) -> [InstalledApp] {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        var result = apps.filter { app in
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
        case .largest:
            result.sort { (sizes[$0.url] ?? -1) > (sizes[$1.url] ?? -1) }
        }
        return result
    }
}

extension Applications {
    public func triage(measure: Bool, ignoring ignored: IgnoreList) throws -> AppTriage {
        try triage(measure: measure, ignoring: ignored) { url in
            guard let item = MDItemCreateWithURL(nil, url as CFURL) else { return nil }
            return MDItemCopyAttribute(item, kMDItemLastUsedDate) as? Date
        }
    }

    func triage(measure: Bool, ignoring ignored: IgnoreList, lastUse: (URL) -> Date?) throws -> AppTriage {
        let inventory = try scan()
        var dates = [URL: Date]()
        var sizes = [URL: Int64]()
        for app in inventory.apps {
            try Task.checkCancellation()
            guard !ignored.overlaps(app.url), let info = directoryInfo(app.url),
                  Stamp(info) == app.directoryStamp else { continue }
            if let date = lastUse(app.url), date.timeIntervalSince1970 > 0, date <= Date.now {
                dates[app.url] = date
            }
            if measure {
                sizes[app.url] = try autoreleasepool { try ToolItem.allocatedSize(app.url) }
            }
        }
        try Task.checkCancellation()
        return AppTriage(apps: inventory.apps, skipped: inventory.skipped, lastUsed: dates, sizes: sizes)
    }
}
