import Foundation

extension CareCheck {
    // Keep unavailable and intentionally disabled checks distinct from an empty result.
    private static func findings(_ tool: CareTool, count: Int, bytes: Int64? = nil,
                                 skipped: Int = 0, warning: String? = nil, _ detail: String) -> Self {
        var notes = [detail]
        if skipped > 0 { notes.append("\(skipped.formatted()) skipped.") }
        if let warning { notes.append(warning) }
        return Self(tool, skipped > 0 || warning != nil ? .partial : .complete,
                    notes.joined(separator: " "), count: count, bytes: bytes)
    }

    static func cleanup(_ report: Report) -> Self {
        findings(.cleanup, count: report.groups.reduce(0) { $0 + $1.files.count },
                 bytes: CleanupOutcome.total(report.groups.lazy.map { Optional($0.bytes) }), skipped: report.skipped,
                 "Caches and logs at least 30 days old, installers at least a week old.")
    }

    static func advanced(_ report: AdvancedStorage.Report?, enabled: Bool) -> Self {
        guard enabled else { return Self(.advanced, .off, "Optional in manual Smart Scans.") }
        guard let report else { return Self(.advanced, .unavailable, "Couldn’t inspect advanced cleanup locations.") }
        let items = report.entries.compactMap(\.selection)
        return findings(.advanced, count: items.count, bytes: CleanupOutcome.total(items.lazy.map(\.bytes)),
                        skipped: report.skipped, "Old caches, diagnostics and unfinished downloads. Review each before removal.")
    }

    static func browser(_ report: BrowserReport?) -> Self {
        guard let report else { return Self(.browser, .unavailable, "Couldn’t inspect browser caches. Try again.") }
        let warning = report.running.isEmpty ? nil : "Quit \(report.running.joined(separator: ", ")) and rescan."
        return findings(.browser, count: report.items.count, bytes: CleanupOutcome.total(report.items.lazy.map(\.bytes)),
                        skipped: report.skipped, warning: warning, "Web and code caches in closed browsers.")
    }

    static func mail(_ report: MailDownloadReport?, enabled: Bool) -> Self {
        guard enabled else { return Self(.mail, .off, "Optional. macOS may ask for access to Mail downloads.") }
        guard let report, !report.unavailable else {
            return Self(.mail, .unavailable, "Check access to Mail downloads and rescan.")
        }
        if report.running { return Self(.mail, .unavailable, "Quit Mail and rescan to check downloaded attachments.") }
        return findings(.mail, count: report.items.count, bytes: CleanupOutcome.total(report.items.lazy.map(\.bytes)),
                        skipped: report.skipped, "Older attachment copies. Check your edits before removal.")
    }

    static func trash(_ report: TrashReport?, enabled: Bool) -> Self {
        guard enabled else { return Self(.trash, .off, "Optional for manual scans. Trash stays untouched.") }
        guard let report else { return Self(.trash, .unavailable, "Check access to Trash and scan again.") }
        let limited = report.incompleteVolumes || report.bins.contains(where: \.unavailable)
        return findings(.trash, count: report.bins.reduce(0) { $0 + $1.items.count },
                        bytes: CleanupOutcome.total(report.bins.map(\.bytes)),
                        skipped: report.bins.reduce(0) { $0 + $1.skipped },
                        warning: limited ? "Some bins were unavailable." : nil,
                        "Space still in Trash. Review separately to restore or permanently delete eligible files.")
    }

    static func integrity(_ report: IntegrityReport?, enabled: Bool) -> Self {
        guard enabled else { return Self(.integrity, .off, "Offline signature checks are turned off.") }
        guard let report else { return Self(.integrity, .unavailable, "Couldn’t check signatures. Try again after updates.") }
        let review = report.rows.filter { $0.status != .verified }
        let missing = review.filter { $0.status == .unavailable }.count
        let warning = missing > 0 ? "\(missing.formatted()) checks couldn’t finish." : nil
        let detail = review.isEmpty ? "\(report.rows.count.formatted()) signatures verified." : "Review unverified signatures."
        return findings(.integrity, count: review.count, skipped: report.skipped, warning: warning,
                        "\(detail) Signatures alone can’t rule out malware.")
    }

    private static func startupWarning(_ report: StartupReport) -> String? {
        if let warning = report.warnings.first { return warning }
        return report.items.contains { $0.source == .userAgent && $0.enabled == nil }
            ? "Some agents have unknown launch settings." : nil
    }

    static func startup(_ report: StartupReport?, flagged: Int) -> Self {
        guard let report else { return Self(.startup, .unavailable, "Couldn’t read startup configuration.") }
        return findings(.startup, count: flagged, skipped: report.skipped, warning: startupWarning(report),
                        "Enabled user agents with duplicate labels, unverified programs or permission concerns.")
    }

    static func agents(_ report: StartupReport?) -> Self {
        guard let report else { return Self(.agents, .unavailable, "Couldn’t read launch settings.") }
        let count = report.items.filter { $0.enabled == true && $0.source == .userAgent && !$0.needsReview }.count
        return findings(.agents, count: count, skipped: report.skipped, warning: startupWarning(report),
                        "Other enabled user agents. Some may be idle or required by your apps.")
    }

    static func running(_ result: CarePerformance) -> Self {
        let apps = result.observations.filter(\.needsReview).count
        let groups = result.workers.filter(\.needsReview).count
        let brief = result.observations.count - apps
        var notes = ["Review sustained CPU or memory use (60 s) and repeated disk writes."]
        if !result.workers.isEmpty {
            notes.append("\(groups) of \(result.workers.count) background groups flagged for load, sustained count or rapid growth.")
        }
        if brief > 0 { notes.append("\(brief) brief or provisional · excluded from findings.") }
        if result.interrupted { notes.append("Sampling gap. History restarted.") }
        if result.shortHistories > 0 {
            notes.append("\(result.shortHistories) with under a minute of history. Retry after a minute of monitoring.")
        }
        var warnings = [String]()
        if result.incomplete { warnings.append("Some processes couldn’t be measured.") }
        if result.workersIncomplete { warnings.append("Background grouping or counters are incomplete.") }
        if result.missingWrites > 0 { warnings.append("Write readings unavailable for \(result.missingWrites).") }
        return findings(.running, count: apps + groups, skipped: result.skipped,
                        warning: warnings.isEmpty ? nil : warnings.joined(separator: " "), notes.joined(separator: " "))
    }

    public static func updates(_ report: UpdateCheck?, enabled: Bool) -> Self {
        guard enabled else { return Self(.updates, .off, "Optional. Checking versions downloads the public Homebrew catalog.") }
        guard let report else { return Self(.updates, .unavailable, "Couldn’t check for updates. Try again.") }
        let compared = report.rows.filter(\.checked).count
        if compared == 0, let warning = report.warnings.last {
            return Self(.updates, .unavailable, warning)
        }
        let unmatched = report.rows.count - compared
        let detail = unmatched == 0 ? "Compare versions and review eligible updates in App Updates." :
            "\(compared.formatted()) compared. \(unmatched.formatted()) need their own updater or the App Store."
        return findings(.updates, count: report.rows.filter(\.available).count, warning: report.warnings.first, detail)
    }

    static func unused(_ triage: AppTriage?, count: Int) -> Self {
        guard let triage else { return Self(.unused, .unavailable, "Couldn’t check app usage. Review Applications access.") }
        let unknown = triage.apps.count - triage.lastUsed.count
        let dates = unknown > 0 ? " \(unknown.formatted()) without a usable date." : ""
        return findings(.unused, count: count, skipped: triage.skipped,
                        "Last used at least 90 days ago according to Spotlight. Running apps excluded." + dates)
    }

    static func leftovers(_ report: (items: [ToolItem], skipped: Int)?) -> Self {
        guard let report else { return Self(.leftovers, .unavailable, "Couldn’t verify installed apps or support files.") }
        return findings(.leftovers, count: report.items.count, bytes: CleanupOutcome.total(report.items.lazy.map(\.bytes)),
                        skipped: report.skipped, "Possible remnants of removed apps. Check each path.")
    }

    static func files(_ smart: SmartReport) -> Self {
        guard let report = smart.files else { return noFolders(.files, smart) }
        return findings(.files, count: smart.largeOrOld.count, bytes: smart.largeOrOld.bytes, skipped: report.skipped,
                        "At least 100 MB or last changed 90 days ago or more.")
    }

    private static func noFolders(_ tool: CareTool, _ smart: SmartReport) -> Self {
        smart.coverage.isEmpty ? Self(tool, .off, "No personal folders selected.") :
            Self(tool, .unavailable, "Selected folders unavailable or excluded. Check access and the Ignore List.")
    }

    static func duplicates(_ smart: SmartReport) -> Self {
        guard let report = smart.duplicates else { return noFolders(.duplicates, smart) }
        let extras = report.groups.lazy.map { Optional(report.copySelection.savings(in: $0)) }
        let protected = report.groups.filter { $0.copyProtection != nil }.count
        let detail = protected == 0 ? "Matching groups. Size excludes one copy in each group."
            : "\(protected) groups protected by metadata checks. Size excludes protected groups and retained copies."
        return findings(.duplicates, count: report.groups.count, bytes: CleanupOutcome.total(extras),
                        skipped: report.skipped, detail)
    }

    static func similar(_ smart: SmartReport, enabled: Bool) -> Self {
        guard enabled else { return Self(.similar, .off, "Optional comparison of images in selected folders.") }
        guard let report = smart.similar else { return noFolders(.similar, smart) }
        return findings(.similar, count: report.groups.count, skipped: report.skipped,
                        "Visually similar groups. Compare images before choosing what to keep.")
    }

    static func developer(_ smart: SmartReport) -> Self {
        findings(.developer, count: smart.xcode.count, bytes: CleanupOutcome.total(smart.xcode.lazy.map(\.bytes)),
                 skipped: smart.xcodeSkipped, "Generated folders with no changes in seven days.")
    }
}
