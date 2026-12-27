import Foundation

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
              !current.version.isEmpty, current.version.utf8.count <= 128,
              current.version.rangeOfCharacter(from: .controlCharacters) == nil else { return nil }
        return current
    }
}
