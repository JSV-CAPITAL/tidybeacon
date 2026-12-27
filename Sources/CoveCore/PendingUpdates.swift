import Foundation

/// Saved intent only. Installation always requires a fresh, independently eligible offer and confirmation.
public struct PendingUpdates: Sendable {
    private struct Entry: Equatable, Codable, Sendable {
        let bundle: String
        let path: String
        let source: String
        let installed: String
        let latest: String

        init(_ item: AppUpgrade) {
            bundle = item.bundleID
            path = item.appURL.path
            source = item.source
            installed = item.installed
            latest = item.latest
        }

        init?(_ row: UpdateRow) {
            guard let channel = row.manualChannel, let target = row.offeredVersion,
                  let next = AppVersion(target), let current = AppVersion(row.app.version), next > current else { return nil }
            bundle = row.app.bundleID
            path = row.id.path
            source = "Manual/" + channel.rawValue
            installed = row.app.version
            latest = target
        }

        var manual: Bool { source.hasPrefix("Manual/") }

        func satisfied(by row: UpdateRow) -> Bool {
            guard row.app.bundleID == bundle, row.id.path == path,
                  let version = AppVersion(row.app.version),
                  let target = AppVersion(String(latest.prefix { $0 != "," })) else { return false }
            return version >= target
        }
    }

    private var entries: [Entry]
    public var count: Int { entries.count }
    public var names: [String] { entries.map { ($0.path as NSString).lastPathComponent } }

    public var manualCount: Int { entries.filter(\.manual).count }
    public func manualTarget(_ row: UpdateRow) -> String? {
        entries.first { $0.manual && $0.path == row.id.path && $0.bundle == row.app.bundleID }?.latest
    }

    public func tracking(_ row: UpdateRow) -> Bool { manualTarget(row) != nil }

    public func canTrack(_ row: UpdateRow) -> Bool {
        Entry(row) != nil && !entries.contains { $0.path == row.id.path || $0.bundle == row.app.bundleID }
    }

    public mutating func track(_ row: UpdateRow) {
        guard canTrack(row), let entry = Entry(row) else { return }
        entries.append(entry)
    }

    public mutating func forget(_ row: UpdateRow) {
        entries.removeAll { $0.manual && $0.path == row.id.path && $0.bundle == row.app.bundleID }
    }

    public mutating func confirmManual(_ verified: [UpdateRow]) {
        entries.removeAll { entry in entry.manual && verified.contains(where: entry.satisfied) }
    }

    public init(saved: Data? = nil) {
        guard let saved, saved.count <= 1_048_576,
              let list = try? JSONDecoder().decode([Entry].self, from: saved),
              Set(list.map(\.bundle)).count == list.count,
              list.allSatisfy({ $0.path.hasPrefix("/") && $0.path.hasSuffix(".app") &&
                  $0.path.rangeOfCharacter(from: .controlCharacters) == nil })
        else { entries = []; return }
        entries = list
    }

    public var saved: Data? { entries.isEmpty ? nil : try? JSONEncoder().encode(entries) }

    public mutating func begin(_ queue: UpdateQueue) {
        let replacing = Set(queue.items.map(\.bundleID))
        entries.removeAll { replacing.contains($0.bundle) }
        entries += queue.items.map(Entry.init)
    }

    public mutating func record(_ result: ActivityRecord, for item: AppUpgrade) {
        guard result.kind == .upgrade, !result.failed, result.updateSkip == nil else { return }
        entries.removeAll { $0 == Entry(item) }
    }

    public mutating func recheck(_ report: UpdateCheck) -> UpdateQueue? {
        let byBundle = Dictionary(grouping: report.rows, by: \.app.bundleID)
        entries.removeAll { saved in
            byBundle[saved.bundle]?.contains(where: saved.satisfied) == true
        }
        let matching = entries.compactMap { saved -> AppUpgrade? in
            guard !saved.manual, let rows = byBundle[saved.bundle], rows.count == 1, let item = rows.first?.installable,
                  saved == Entry(item) else { return nil }
            return item
        }
        return UpdateQueue(matching)
    }
}

extension UpdateRow {
    public enum ManualChannel: String, CaseIterable, Sendable {
        case store = "App Store"
        case publisher = "Publisher"
        case inApp = "Update in the app"
    }

    public var manualChannel: ManualChannel? {
        guard available, installable == nil else { return nil }
        if catalog?.status == .appStore || release?.source == "App Store" { return .store }
        if release != nil || catalog?.publisherURL != nil { return .publisher }
        return .inApp
    }

    public var manualUpdateReason: String? {
        if incompatible { return "Check the required macOS version before updating." }
        guard installable == nil else { return nil }
        if catalog?.status == .appStore || release?.source == "App Store" {
            return "Use the App Store to update this purchase with the account that owns it."
        }
        guard available else {
            return checked ? nil : "No reliable version match. Check the app’s own update menu."
        }
        if let reason = brewBlock ?? release?.publisherBlock { return reason }
        if app.blocked != nil { return "This copy is protected. Ask its owner to update it." }
        if let release {
            return release.package == nil
                ? "This release only provides version information here. Use the publisher’s updater."
                : "Check again to verify this installation before updating."
        }
        if app.declaresSparkle { return "The app has its own updater. Its feed hasn’t been verified for direct installation." }
        return "A catalog listing can suggest a version. In-app installation requires a matching supported package and verified source."
    }
}
