import Foundation

extension InstalledApp {
    var hasReviewableVersion: Bool {
        !version.isEmpty && version.utf8.count <= 128 && version.rangeOfCharacter(from: .controlCharacters) == nil
    }
}

extension Applications {
    /// A publisher or App Store update can legitimately replace the bundle at the scanned path.
    public func currentVersion(of app: InstalledApp) -> String? {
        currentApp(matching: app)?.version
    }

    public func matchesForUpdate(_ app: InstalledApp) -> Bool {
        currentApp(matching: app)?.sameInstallation(as: app) == true
    }

    func currentApp(matching app: InstalledApp) -> InstalledApp? {
        guard roots.contains(where: { $0.path == app.url.deletingLastPathComponent().path }),
              let current = inspect(app.url), current.bundleID == app.bundleID,
              current.hasReviewableVersion else { return nil }
        return current
    }
}
