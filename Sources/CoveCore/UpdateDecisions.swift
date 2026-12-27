import Foundation

public struct UpdateDeferral: Codable, Sendable, Equatable {
    public let version: String
    public let remindAt: Date?

    public init?(row: UpdateRow, remindAt: Date? = nil) {
        guard row.available, let version = row.offeredVersion, AppVersion(version) != nil else { return nil }
        self.version = version
        self.remindAt = remindAt
    }

    func hides(_ row: UpdateRow, now: Date) -> Bool {
        guard row.available, let latest = row.offeredVersion, let offered = AppVersion(latest),
              offered == AppVersion(version) else { return false }
        return remindAt.map { now < $0 } ?? true
    }
}

extension UpdateRow {
    public var offeredVersion: String? {
        if let release { return release.version }
        if let upgrade { return upgrade.latest.components(separatedBy: ",").first }
        return catalog?.latest
    }
}

extension UpdateCheck {
    public func visible(ignoring ignored: Set<String>, deferred: [String: UpdateDeferral], now: Date = .now) -> Self {
        let visible = rows.filter { row in
            let key = row.app.bundleID.lowercased()
            return !ignored.contains(key) && deferred[key]?.hides(row, now: now) != true
        }
        return Self(rows: visible, warnings: warnings, date: date, catalogFailed: catalogFailed)
    }

    /// A local version change invalidates every installer reviewed against the old bundle.
    public func rechecking(_ paths: Set<URL>, using apps: Applications) async
        -> (report: Self, changed: [UpdateRow], verified: [URL: String]) {
        var changed = [UpdateRow]()
        var verified = [URL: String]()
        let next = rows.map { row in
            guard paths.contains(row.id), !Task.isCancelled, let current = apps.currentApp(matching: row.app) else { return row }
            verified[row.id] = current.version
            guard current.version != row.app.version else { return row }
            let match = row.catalog.map { old -> CatalogMatch in
                let status: CatalogMatch.Status
                if old.status == .appStore { status = .appStore }
                else if let latest = old.latest.flatMap(AppVersion.init), let version = AppVersion(current.version) {
                    status = version < latest ? .newer : .noNewer
                } else { status = .unknown }
                return CatalogMatch(app: current, status: status, latest: old.latest, token: old.token)
            }
            let refreshed = UpdateRow(app: current, catalog: match, upgrade: nil, release: row.release)
            changed.append(refreshed)
            return refreshed
        }
        return (Self(rows: next, warnings: warnings, date: date, catalogFailed: catalogFailed), changed, verified)
    }
}
