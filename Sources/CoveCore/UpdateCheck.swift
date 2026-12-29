import Foundation

/// Session-only. Persisted schedules store an offset and aggregate counts, never purchase identifiers.
public struct StoreLookup: Sendable {
    public enum Status: String, Sendable {
        case waiting = "Not checked in this batch"
        case failed = "Request failed or invalid reply"
        case unlisted = "No unique, usable regional listing"
        case verified = "Listing matched"
    }
    public let status: Status
    public let date: Date?
    public let region: String
    public let scheduled: Bool
    let receipt: Stamp
}

public struct UpdateRow: Identifiable, Sendable {
    public var id: URL { app.url }
    public let app: InstalledApp
    public let catalog: CatalogMatch?
    public let upgrade: BrewUpdate?
    public let release: AppRelease?
    var brewBlock: String?
    public internal(set) var scheduledAt: Date?
    var catalogAt: Date?
    public internal(set) var storeLookup: StoreLookup?
    public internal(set) var manualAt: Date?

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
                                 previous: UpdateCheck?, excluding: Set<String>, ignoring: IgnoreList,
                                 storeOffset: Int? = nil) async throws -> Self {
        try Task.checkCancellation()
        return try await run(apps: apps, inventory: apps.inventory(ignoring: ignoring), catalog: catalog, brew: nil,
                             includeStore: due.contains(.store), includePublishers: due.contains(.publishers),
                             excluding: excluding, due: due, previous: previous, storeOffset: storeOffset, progress: { _, _ in })
    }

    public func manualStoreCount(_ status: StoreLookup.Status) -> Int {
        Set(rows.compactMap { row -> String? in
            guard let lookup = row.storeLookup, !lookup.scheduled, lookup.status == status else { return nil }
            return row.app.bundleID
        }).count
    }

    public func continueStore(apps: Applications, catalog: AppCatalog, enabled: Bool, retry: Bool,
                              excluding: Set<String>, ignoring rules: IgnoreList,
                              progress: @Sendable (String, Int) -> Void) async throws -> Self {
        let status: StoreLookup.Status = retry ? .failed : .waiting
        guard enabled, manualStoreCount(status) > 0 else { throw CocoaError(.fileReadNoPermission) }
        try Task.checkCancellation()
        progress("Rechecking installed purchases", -1)
        return try await Self.run(apps: apps, inventory: apps.inventory(ignoring: rules), catalog: catalog,
                                  brew: nil, includeStore: true, includePublishers: false, excluding: excluding,
                                  previous: self, continuing: status, progress: progress)
    }

    static func run(apps: Applications, inventory: AppInventory, catalog: AppCatalog, brew: BrewUpdates?,
                    includeStore: Bool, includePublishers: Bool, excluding: Set<String>,
                    due: Set<VersionSource>? = nil, previous: UpdateCheck? = nil,
                    storeOffset: Int? = nil, continuing: StoreLookup.Status? = nil,
                    progress: @Sendable (String, Int) -> Void) async throws -> Self {
        var warnings = [String]()
        if inventory.skipped > 0 { warnings.append("Skipped \(inventory.skipped) unsupported or inaccessible entries.") }

        var matches = [URL: CatalogMatch]()
        let prior = Dictionary((previous?.rows ?? []).map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var catalogFailed = continuing != nil && previous?.catalogFailed == true
        var sources = [VersionSource: UpdateSchedule.Coverage]()
        let checkCatalog = continuing == nil && (due?.contains(.catalog) ?? true)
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
        var lookups = [URL: StoreLookup]()
        let region = AppRelease.country
        if includeStore || includePublishers {
            progress(continuing == nil ? "Checking optional update sources" : "Checking App Store listings", -1)
            // Broader local discovery never expands identifier-bearing requests.
            let targets = inventory.apps.filter { app in
                app.blocked == nil && !excluding.contains(app.bundleID.lowercased()) && apps.matchesForUpdate(app)
            }
            let selected = continuing.map { status in
                var receipts = [URL: Stamp]()
                for app in targets {
                    guard let row = prior[app.url], row.app.sameInstallation(as: app),
                          let lookup = row.storeLookup, !lookup.scheduled, lookup.status == status,
                          lookup.region == region else { continue }
                    receipts[app.url] = lookup.receipt
                }
                return receipts
            }
            let result = try await AppRelease.check(targets, store: includeStore, publishers: includePublishers,
                                                    duplicateIDs: duplicates, reviewInstallers: due == nil,
                                                    storeOffset: storeOffset ?? 0, selectedStore: selected,
                                                    fetch: catalog.fetchRelease)
            releases = result.releases
            sources = result.coverage
            lookups = result.lookups
            let missed = sources.values.reduce(0) { $0 + $1.total - $1.limited - $1.matched }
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
        let rows = try inventory.apps.compactMap { app -> UpdateRow? in
            try Task.checkCancellation()
            guard apps.unchangedForReview(app) else {
                coverage.invalidate(app.url)
                return nil
            }
            let receipt = app.url.appending(path: "Contents/_MASReceipt/receipt")
            let stamp = metadata(receipt).map(Stamp.init)
            let store = stamp != nil
            let old = prior[app.url].flatMap { row in
                row.app.sameInstallation(as: app) && row.app.blocked == app.blocked &&
                    (row.catalog?.status == .appStore) == store ? row : nil
            }
            let excluded = excluding.contains(app.bundleID.lowercased())
            if continuing != nil, !store, !excluded, let old,
               !duplicates.contains(app.bundleID.lowercased()) { return old }
            var match = store
                ? CatalogMatch(app: app, status: .appStore, latest: nil, token: nil)
                : matches[app.url]
            let candidates = upgrades[app.url.path] ?? []
            var release = releases[app.url]
            var lookup = lookups[app.url]
            var catalogAt = due != nil && checkCatalog && match != nil && !store ? checkedAt : nil
            var scheduledAt = due != nil && release != nil ? checkedAt : catalogAt
            // A partial retry can retain other sources only for the same reviewed installation.
            if let due, let old, old.scheduledAt != nil {
                if !checkCatalog && !store {
                    match = old.catalog
                    catalogAt = old.catalogAt
                    if release == nil { scheduledAt = catalogAt }
                }
                if !store, !due.contains(.publishers), let saved = old.release, !excluded, app.blocked == nil {
                    release = saved
                    scheduledAt = old.scheduledAt
                }
            }
            // Preserve earlier pages only for the exact app, receipt, country and consent context.
            if store, !excluded, app.blocked == nil, let old, let saved = old.storeLookup,
               saved.scheduled == (due != nil), saved.receipt == stamp, saved.region == region,
               (lookup == nil && (continuing != nil || due?.contains(.store) == false)) ||
                (lookup?.status == .waiting && storeOffset != nil && saved.date != nil) {
                lookup = saved
                release = old.release
                scheduledAt = old.scheduledAt
            }
            if (release != nil && release?.receipt != stamp) || (lookup != nil &&
                (lookup?.receipt != stamp || directoryInfo(receipt.deletingLastPathComponent()) == nil)) {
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
                             catalogAt: catalogAt, storeLookup: lookup,
                             manualAt: due == nil && !store && checkCatalog ? checkedAt : nil)
        }
        if coverage.issues.count > inventory.skipped {
            warnings.append("Some installations changed during the check. Check again after updates finish.")
        }
        for (source, result) in sources {
            let valid = Set(rows.compactMap { row -> String? in
                if source == .store && lookups[row.id]?.status != .verified { return nil }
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
        if rows.contains(where: { $0.storeLookup?.status == .waiting }) {
            warnings.append(due == nil ? "More purchases are available to check in App Updates." :
                                "Some purchases haven’t been checked. Review scheduled rotation in Sources & Coverage.")
        }
        if continuing != nil || rows.contains(where: { ($0.scheduledAt ?? checkedAt) < checkedAt }) {
            warnings.append("Includes earlier comparisons. Check each app’s details for the time. Use Check Again for new or changed installations.")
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
