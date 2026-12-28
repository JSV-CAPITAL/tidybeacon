import Foundation

public struct UpdateRow: Identifiable, Sendable {
    public var id: URL { app.url }
    public let app: InstalledApp
    public let catalog: CatalogMatch?
    public let upgrade: BrewUpdate?
    public let release: AppRelease?
    var brewBlock: String?
    public internal(set) var scheduledAt: Date?
    var catalogAt: Date?

    public var incompatible: Bool { release?.requiresNewerSystem == true }
    public var available: Bool {
        if let release {
            guard !incompatible, let current = AppVersion(app.version), let latest = AppVersion(release.version)
            else { return false }
            return current < latest
        }
        return upgrade != nil || catalog?.status == .newer
    }
    public var checked: Bool {
        if release != nil { return AppVersion(app.version) != nil }
        return available || catalog?.status == .noNewer
    }

    public var releaseNotes: URL? {
        if let release { return release.notesURL }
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
    public internal(set) var inventory = AppInventoryCoverage()
    public internal(set) var sources = [VersionSource: UpdateSchedule.Coverage]()

    public func excluding(_ bundleIDs: Set<String>) -> Self {
        visible(ignoring: bundleIDs, deferred: [:])
    }

    public static func run(apps: Applications, catalog: AppCatalog, brew: BrewUpdates?,
                           includeStore: Bool = false, includePublishers: Bool = false, excluding: Set<String> = [],
                           ignoring ignored: IgnoreList = .init(), progress: @Sendable (String, Int) -> Void) async throws -> Self {
        progress("Reading installed apps", -1)
        return try await run(apps: apps, inventory: apps.inventory(ignoring: ignored), catalog: catalog, brew: brew,
                             includeStore: includeStore, includePublishers: includePublishers, excluding: excluding,
                             progress: progress)
    }

    public static func scheduled(apps: Applications, catalog: AppCatalog, due: Set<VersionSource>,
                                 previous: UpdateCheck?, excluding: Set<String>, ignoring: IgnoreList) async throws -> Self {
        try Task.checkCancellation()
        return try await run(apps: apps, inventory: apps.inventory(ignoring: ignoring), catalog: catalog, brew: nil,
                             includeStore: due.contains(.store), includePublishers: due.contains(.publishers),
                             excluding: excluding, due: due, previous: previous, progress: { _, _ in })
    }

    static func run(apps: Applications, inventory: AppInventory, catalog: AppCatalog, brew: BrewUpdates?,
                    includeStore: Bool, includePublishers: Bool, excluding: Set<String>,
                    due: Set<VersionSource>? = nil, previous: UpdateCheck? = nil,
                    progress: @Sendable (String, Int) -> Void) async throws -> Self {
        var warnings = [String]()
        if inventory.skipped > 0 { warnings.append("Skipped \(inventory.skipped) unsupported or inaccessible entries.") }

        var matches = [URL: CatalogMatch]()
        var catalogFailed = false
        var sources = [VersionSource: UpdateSchedule.Coverage]()
        let checkCatalog = due?.contains(.catalog) ?? true
        if checkCatalog && !inventory.apps.isEmpty {
            progress("Checking the public version catalog", -1)
            do {
                for match in try await catalog.check(inventory.apps) { matches[match.id] = match }
            } catch {
                try Task.checkCancellation()
                catalogFailed = true
                warnings.append("Couldn’t check the public catalog. Check your connection and try again.")
            }
        }
        let groups = Dictionary(grouping: inventory.apps, by: { $0.bundleID.lowercased() })
        let duplicates = Set(groups.filter { $0.value.count > 1 }.keys)
        var releases = [URL: AppRelease]()
        if includeStore || includePublishers {
            progress("Checking optional update sources", -1)
            // Broader local discovery never expands identifier-bearing requests.
            let targets = inventory.apps.filter { app in
                app.blocked == nil && !excluding.contains(app.bundleID.lowercased()) && apps.matchesForUpdate(app)
            }
            let result = try await AppRelease.check(targets, store: includeStore, publishers: includePublishers,
                                                    duplicateIDs: duplicates, reviewInstallers: due == nil,
                                                    fetch: catalog.fetchRelease)
            releases = result.releases
            sources = result.coverage
            let missed = sources.values.reduce(0) { $0 + $1.total - $1.matched }
            if missed > 0 {
                let count = missed == 1 ? "1 optional listing" : "\(missed) optional listings"
                warnings.append("Couldn’t verify \(count). Other comparisons may still be available.")
            }
        }
        var upgrades = [String: [BrewUpdate]]()
        var blocks = [URL: String]()
        if let brew {
            try Task.checkCancellation()
            progress("Checking Homebrew receipts and versions", -1)
            do {
                let report = try brew.scan()
                blocks = report.blocks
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
        var coverage = inventory.coverage
        let checkedAt = Date()
        let prior = Dictionary((previous?.rows ?? []).map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let rows = try inventory.apps.compactMap { app -> UpdateRow? in
            try Task.checkCancellation()
            guard apps.unchangedForReview(app) else {
                coverage.invalidate(app.url)
                return nil
            }
            let receipt = app.url.appending(path: "Contents/_MASReceipt/receipt")
            let stamp = metadata(receipt).map(Stamp.init)
            let store = stamp != nil
            var match = store
                ? CatalogMatch(app: app, status: .appStore, latest: nil, token: nil)
                : matches[app.url]
            let candidates = upgrades[app.url.path] ?? []
            var release = releases[app.url]
            var catalogAt = due != nil && checkCatalog && match != nil && !store ? checkedAt : nil
            var scheduledAt = due != nil && release != nil ? checkedAt : catalogAt
            // A partial retry can retain other sources only for the same reviewed installation.
            if let due, let old = prior[app.url], old.scheduledAt != nil, old.app.sameInstallation(as: app),
               old.app.blocked == app.blocked, (old.catalog?.status == .appStore) == store {
                if !checkCatalog && !store {
                    match = old.catalog
                    catalogAt = old.catalogAt
                    if release == nil { scheduledAt = catalogAt }
                }
                if !due.contains(store ? .store : .publishers), let saved = old.release,
                   !excluding.contains(app.bundleID.lowercased()), app.blocked == nil {
                    release = saved
                    scheduledAt = old.scheduledAt
                }
            }
            if let release, release.receipt != stamp || (store && directoryInfo(receipt.deletingLastPathComponent()) == nil) {
                coverage.invalidate(app.url)
                return nil
            }
            var upgrade: BrewUpdate?
            let restricted = app.blocked ?? (duplicates.contains(app.bundleID.lowercased()) ?
                "Multiple copies have this identifier. Use the publisher’s updater for the intended copy." : nil)
            if restricted == nil, candidates.count == 1, let candidate = candidates.first,
               candidate.bundleID == app.bundleID, match?.status != .appStore,
               release?.allows(candidate, for: app) != false,
               match?.token == nil || match?.token == candidate.token {
                upgrade = candidate
            }
            let reason = candidates.isEmpty ? blocks[app.url] :
                "The Homebrew package doesn’t uniquely agree with this app and the other version sources."
            return UpdateRow(app: app, catalog: match, upgrade: upgrade, release: release,
                             brewBlock: restricted ?? (upgrade == nil ? reason : nil), scheduledAt: scheduledAt,
                             catalogAt: catalogAt)
        }
        if coverage.issues.count > inventory.skipped {
            warnings.append("Some installations changed during the check. Check again after updates finish.")
        }
        for (source, result) in sources {
            let valid = Set(rows.compactMap { row -> String? in
                guard let release = row.release, (release.source == "App Store") == (source == .store) else { return nil }
                return row.app.bundleID
            })
            sources[source] = .init(matched: valid.count, total: result.total, limited: result.limited, failed: result.failed)
        }
        if checkCatalog {
            let eligible = rows.filter { $0.catalog?.status != .appStore }
            let matched = eligible.filter { $0.catalog?.status == .newer || $0.catalog?.status == .noNewer }
            sources[.catalog] = .init(matched: matched.count, total: eligible.count, limited: 0, failed: catalogFailed)
        }
        if rows.contains(where: { ($0.scheduledAt ?? checkedAt) < checkedAt }) {
            warnings.append("Includes earlier comparisons from other sources. Check each app’s details for the time.")
        }
        return Self(rows: rows, warnings: warnings, date: checkedAt, catalogFailed: catalogFailed, inventory: coverage,
                    sources: sources)
    }
}

extension UpdateRow {
    /// Every visible installation has exactly one outcome, including inconclusive checks.
    public enum Coverage: String, CaseIterable, Sendable {
        case publisherImage = "Publisher · signed disk image"
        case publisherZIP = "Publisher · signed ZIP"
        case brew = "Homebrew"
        case manual = "Manual update"
        case incompatible = "Requires newer macOS"
        case unchecked = "No reliable comparison"
        case current = "No newer version found"
    }

    public var coverage: Coverage {
        if incompatible { return .incompatible }
        if let installer = installable {
            switch installer {
            case .publisher(let update): return update.isDiskImage ? .publisherImage : .publisherZIP
            case .brew: return .brew
            }
        }
        if available { return .manual }
        return checked ? .current : .unchecked
    }
}

extension UpdateCheck {
    public var coverage: [UpdateRow.Coverage: Int] {
        rows.reduce(into: [:]) { $0[$1.coverage, default: 0] += 1 }
    }
}
