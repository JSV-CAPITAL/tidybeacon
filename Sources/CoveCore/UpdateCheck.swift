import Foundation

public struct UpdateRow: Identifiable, Sendable {
    public var id: URL { app.url }
    public let app: InstalledApp
    public let catalog: CatalogMatch?
    public let upgrade: BrewUpdate?

    public var available: Bool { upgrade != nil || catalog?.status == .newer }
    public var checked: Bool { available || catalog?.status == .noNewer }

    public var releaseNotes: URL? {
        guard let key = upgrade?.token ?? catalog?.token, let path = Self.notes[key] else { return nil }
        return URL(string: "https://" + path)
    }

    // Only publisher destinations reviewed here can be opened from a catalog match.
    private static let notes = [
        "brave-browser": "github.com/brave/brave-browser/releases",
        "docker-desktop": "docs.docker.com/desktop/release-notes/",
        "firefox": "www.mozilla.org/firefox/releases/",
        "github": "desktop.github.com/release-notes/",
        "google-chrome": "support.google.com/chrome/a/answer/7679408",
        "obsidian": "obsidian.md/changelog/",
        "ollama-app": "github.com/ollama/ollama/releases",
        "raycast": "www.raycast.com/changelog",
        "rectangle": "github.com/rxhanson/Rectangle/releases",
        "signal": "github.com/signalapp/Signal-Desktop/releases",
        "slack": "slack.com/release-notes/mac",
        "visual-studio-code": "code.visualstudio.com/updates/archive",
        "zed": "zed.dev/releases"
    ]
}

public struct UpdateCheck: Sendable {
    public let rows: [UpdateRow]
    public let warnings: [String]
    public let date: Date
    public let catalogFailed: Bool

    public func excluding(_ bundleIDs: Set<String>) -> Self {
        guard !bundleIDs.isEmpty else { return self }
        return Self(rows: rows.filter { !bundleIDs.contains($0.app.bundleID.lowercased()) },
                    warnings: warnings, date: date, catalogFailed: catalogFailed)
    }

    public static func run(apps: Applications, catalog: AppCatalog, brew: BrewUpdates?,
                           progress: @Sendable (String, Int) -> Void) async throws -> Self {
        progress("Reading installed apps", -1)
        let inventory = try apps.scan()
        var warnings = [String]()
        if inventory.skipped > 0 { warnings.append("Skipped \(inventory.skipped) unsupported or inaccessible entries.") }

        var matches = [URL: CatalogMatch]()
        var catalogFailed = false
        if !inventory.apps.isEmpty {
            progress("Checking the public version catalog", -1)
            do {
                for match in try await catalog.check(inventory.apps) { matches[match.id] = match }
            } catch {
                try Task.checkCancellation()
                catalogFailed = true
                warnings.append("Couldn’t check the public catalog. Check your connection and try again.")
            }
        }
        var upgrades = [String: [BrewUpdate]]()
        if let brew {
            try Task.checkCancellation()
            progress("Checking Homebrew receipts and versions", -1)
            do {
                let report = try brew.scan()
                upgrades = Dictionary(grouping: report.updates, by: { $0.appURL.path })
                if report.skipped > 0 {
                    warnings.append("Homebrew excluded \(report.skipped) packages from in-app upgrades.")
                }
            } catch {
                try Task.checkCancellation()
                warnings.append(error.localizedDescription)
            }
        }
        try Task.checkCancellation()
        let rows = inventory.apps.map { app in
            let receipt = app.url.appending(path: "Contents/_MASReceipt/receipt")
            let match = metadata(receipt) != nil
                ? CatalogMatch(app: app, status: .appStore, latest: nil, token: nil)
                : matches[app.url]
            let candidates = upgrades[app.url.path] ?? []
            var upgrade: BrewUpdate?
            if candidates.count == 1, let candidate = candidates.first,
               candidate.bundleID == app.bundleID, match?.status != .appStore,
               match?.token == nil || match?.token == candidate.token {
                upgrade = candidate
            }
            return UpdateRow(app: app, catalog: match, upgrade: upgrade)
        }
        return Self(rows: rows, warnings: warnings, date: .now, catalogFailed: catalogFailed)
    }
}
