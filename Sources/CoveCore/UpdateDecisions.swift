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
        return Self(rows: visible, warnings: warnings, date: date, catalogFailed: catalogFailed, inventory: inventory, sources: sources)
    }

    /// A local version change invalidates every installer reviewed against the old bundle.
    public func rechecking(_ paths: Set<URL>, using apps: Applications) async
        -> (report: Self, changed: [UpdateRow], verified: [URL: String], invalidated: Set<URL>) {
        var invalidated = Set<URL>()
        var coverage = inventory
        var changed = [UpdateRow]()
        var verified = [URL: String]()
        let next = rows.compactMap { row -> UpdateRow? in
            guard paths.contains(row.id), !Task.isCancelled else { return row }
            guard let current = apps.observedCopy(of: row.app), current.hasReviewableVersion,
                  current.blocked == row.app.blocked else {
                coverage.invalidate(row.id)
                invalidated.insert(row.id)
                return nil
            }
            verified[row.id] = current.version
            if current.sameInstallation(as: row.app) { return row }
            guard current.version != row.app.version else {
                coverage.invalidate(row.id)
                invalidated.insert(row.id)
                return nil
            }
            let match = row.catalog.map { old -> CatalogMatch in
                let status: CatalogMatch.Status
                if old.status == .appStore { status = .appStore }
                else if let latest = old.latest.flatMap(AppVersion.init), let version = AppVersion(current.version) {
                    status = version < latest ? .newer : .noNewer
                } else { status = .unknown }
                return CatalogMatch(app: current, status: status, latest: old.latest, token: old.token)
            }
            let refreshed = UpdateRow(app: current, catalog: match, upgrade: nil, release: row.release, brewBlock: row.brewBlock,
                                      scheduledAt: row.scheduledAt, catalogAt: row.catalogAt,
                                      storeLookup: row.release == nil ? nil : row.storeLookup, manualAt: row.manualAt)
            changed.append(refreshed)
            return refreshed
        }
        var notes = warnings
        let message = "An installation changed or disappeared. Check again before reviewing updates."
        if !invalidated.isEmpty && !notes.contains(message) { notes.append(message) }
        return (Self(rows: next, warnings: notes, date: date, catalogFailed: catalogFailed, inventory: coverage, sources: sources),
                changed, verified, invalidated)
    }
}
