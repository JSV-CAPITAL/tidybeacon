import Foundation

/// Session-only snapshots of items skipped before any move. A retry can produce a new
/// review, never an executable copy of the original request or its approvals.
public struct CleanupRetry: Identifiable, Sendable {
    public enum Tool: String, Sendable {
        case advanced = "Advanced Cleanup", ai = "AI Storage", mail = "Mail downloads", leftovers = "Leftovers"
    }

    public enum Review: Sendable {
        case files(Tool, [ToolItem])
        case app(AppPlan)
        case restore([TrashRecovery])

        public var count: Int {
            switch self {
            case .files(_, let items): items.count
            case .app(let plan): plan.items.count
            case .restore(let files): files.count
            }
        }
    }

    private enum Source: Sendable {
        case files(Tool)
        case app(InstalledApp, reset: Bool)
        case restore(Set<UUID>)
    }

    public let id = UUID()
    private let source: Source
    private let items: [ToolItem]

    public var title: String {
        switch source {
        case .files(let tool): tool.rawValue
        case .app(let app, _): app.name
        case .restore: "Put Back"
        }
    }

    public var count: Int {
        if case .restore(let ids) = source { return ids.count }
        return items.count
    }

    private static func skipped(_ results: [ActivityRecord], kind: ActivityRecord.Kind) -> Set<String> {
        Set(results.compactMap {
            $0.kind == kind && $0.failed && $0.fileUseFailure != nil ? $0.detail : nil
        })
    }

    public static func files(_ tool: Tool, _ selection: [ToolItem], results: [ActivityRecord]) -> [Self] {
        let paths = skipped(results, kind: .trash)
        let items = selection.filter { paths.contains($0.url.path) }
        return items.isEmpty ? [] : [Self(source: .files(tool), items: items)]
    }

    public static func smart(_ plan: SmartCleanup.Plan, results: [ActivityRecord]) -> [Self] {
        plan.sections.flatMap { section -> [Self] in
            switch section.id {
            case .advanced: files(.advanced, section.items.compactMap(\.tool), results: results)
            case .mail: files(.mail, section.items.compactMap(\.tool), results: results)
            default: []
            }
        }
    }

    public static func apps(_ plan: AppPlan, results: [ActivityRecord]) -> [Self] {
        let failed = skipped(results, kind: .trash)
        let selection = Set(plan.items.filter { failed.contains($0.url.path) })
        return plan.apps.compactMap { app in
            let items = ([app.bundle].compactMap { $0 } + app.extras).filter(selection.contains)
            guard !items.isEmpty else { return nil }
            return Self(source: .app(app, reset: plan.isReset), items: items)
        }
    }

    public static func restore(_ files: [TrashRecovery], results: [ActivityRecord]) -> [Self] {
        let failed = skipped(results, kind: .restore)
        let ids = Set(files.filter { failed.contains($0.original.path) }.map(\.id))
        return ids.isEmpty ? [] : [Self(source: .restore(ids), items: [])]
    }

    /// Only refresh metadata for the skipped subset. Check actual file use again at move time.
    public func review(ignoring ignored: IgnoreList, history: ActivityHistory?, applications: Applications,
                       isRunning: @Sendable (String) -> Bool, isKnown: @Sendable (String) -> Bool,
                       now: @escaping @Sendable () -> Date = { .now }) throws -> Review? {
        try Task.checkCancellation()
        switch source {
        case .files(let tool):
            let home = applications.home
            let advanced = AdvancedStorage(home: home, now: now)
            let models = AIStorage(home: home, now: now)
            let mail = MailDownloads(home: home, now: now)
            // Leftovers require independent evidence in multiple locations, even on retry.
            let leftovers = tool == .leftovers
                ? Set(try Leftovers(apps: applications).scan(ignoring: ignored, isKnown: isKnown).items) : []
            var fresh = [ToolItem]()
            for item in items where !ignored.overlaps(item.url) {
                try Task.checkCancellation()
                let candidate: ToolItem?
                switch tool {
                case .advanced: candidate = try advanced.retryCandidate(item.url, isRunning: isRunning)
                case .ai: candidate = try models.retryCandidate(item.url, isRunning: isRunning)
                case .mail: candidate = try mail.retryCandidate(item.url, ignoring: ignored, isRunning: isRunning)
                case .leftovers: candidate = leftovers.contains(item) ? item : nil
                }
                if let candidate, candidate == item { fresh.append(candidate) }
            }
            try Task.checkCancellation()
            guard !fresh.isEmpty, Set(fresh.map(\.url)).count == fresh.count else { return nil }
            return .files(tool, fresh)
        case .app(let app, let reset):
            return try reviewApp(app, reset: reset, ignoring: ignored, in: applications, isRunning: isRunning)
        case .restore(let ids):
            guard let history else { return nil }
            let sessions = try RecoverySession.review(history, cleanupID: nil, ignoring: ignored, receiptIDs: ids)
            let ready = sessions.flatMap(\.items).compactMap(\.ready)
            guard !ready.isEmpty, Set(ready.map(\.destinationKey)).count == ready.count else { return nil }
            return .restore(TrashRecovery.restoreOrder(ready))
        }
    }

    private func reviewApp(_ app: InstalledApp, reset: Bool, ignoring ignored: IgnoreList, in apps: Applications,
                           isRunning: (String) -> Bool) throws -> Review? {
        guard !ignored.overlaps(app.url), !isRunning(app.bundleID) else { return nil }
        let fresh: InstalledApp
        if reset || items.contains(where: { $0.url == app.url }) {
            fresh = try apps.prepare(app, ignoring: ignored)
            guard fresh.bundle != nil, fresh.bundle == app.bundle else { return nil }
        } else {
            // The bundle already moved. Require the very same app in Trash. Never offer
            // to uninstall a replacement, even one with an identical bundle identifier.
            let removal = try app.removed ?? apps.removals(since: [app], current: apps.scan().apps, ignoring: ignored).first
            guard let removal, removal.isCurrent(in: apps), !ignored.overlaps(removal.url) else { return nil }
            fresh = try apps.prepare(removal, ignoring: ignored)
        }
        guard fresh.blocked == nil, !fresh.sharedData, !isRunning(app.bundleID) else { return nil }
        let selected = Set(items)
        let extras = (reset ? fresh.resettable : fresh.extras).filter { item in
            guard selected.contains(item) else { return false }
            guard apps.inSupport(item.url) else { return true }
            guard let previous = app.cacheParents[item.url],
                  let parent = directoryInfo(item.url.deletingLastPathComponent()),
                  let support = directoryInfo(apps.supportFolder(app.bundleID)) else { return false }
            return TrashRecovery.sameObject(previous.parent, parent) && TrashRecovery.sameObject(previous.support, support)
        }
        guard let plan = AppPlan([fresh], extras: Set(extras.map(\.url)), reset: reset),
              Set(plan.items).isSubset(of: selected), !plan.conflicts(with: ignored) else { return nil }
        return .app(plan)
    }
}
