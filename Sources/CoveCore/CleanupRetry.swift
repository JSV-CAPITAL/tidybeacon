import Foundation

/// A saved skip can identify a new review. It never holds a plan, consent or an idle verdict.
public struct CleanupRetry: Identifiable, Sendable, Codable {
    public enum Tool: String, Sendable, Codable {
        case advanced = "Advanced Cleanup", ai = "AI Storage", mail = "Mail downloads", leftovers = "Leftovers"
        case browser = "Browser caches", xcode = "Xcode build data"
    }

    public enum Review: Sendable {
        case files(Tool, [ToolItem])
        case trash(TrashPlan, smart: Bool)
        case app(AppPlan)
        case restore([TrashRecovery])

        public var count: Int {
            switch self {
            case .files(_, let items): items.count
            case .trash(let plan, _): plan.files.count
            case .app(let plan): plan.items.count
            case .restore(let files): files.count
            }
        }
    }

    private struct Installation: Sendable, Codable {
        let url: URL
        let bundleID: String
        let directory: Stamp
        let plist: Stamp
        let bundle: Data?
        let owner: AppRecovery?
        let reset: Bool
        var executable: Stamp? = nil
    }

    private enum Source: Sendable, Codable {
        case files(Tool)
        case trash(TrashRetry.Category, smart: Bool)
        case app(Installation)
        case restore
    }

    public struct Item: Identifiable, Sendable, Codable {
        public let id: UUID
        public let url: URL
        public let reason: FileUseFailure?
        fileprivate let identity: Data?
        fileprivate let support: Stamp?
        fileprivate let receiptID: UUID?
        fileprivate var regular: TrashRetry? = nil

        public var estimate: Int64? {
            guard let bytes = regular?.allocated, bytes >= 0 else { return nil }
            return bytes
        }

        func matches(_ candidate: ToolItem) -> Bool {
            identity != nil && url == candidate.url && identity == candidate.retryIdentity
        }
    }

    private static let lifetime: TimeInterval = 7 * 86_400
    public let id: UUID
    public let expires: Date
    private let source: Source
    public private(set) var items: [Item]
    public var count: Int { items.count }

    public var title: String {
        switch source {
        case .files(let tool): tool.rawValue
        case .trash(let category, _): category.rawValue
        case .app(let app) where isUnattempted:
            (items.contains { $0.url == app.url } ? "Uninstall " : "Related files for ") + app.url.deletingPathExtension().lastPathComponent
        case .app(let app): app.url.deletingPathExtension().lastPathComponent
        case .restore: "Put Back"
        }
    }

    public var tool: Tool? {
        if case .files(let tool) = source { return tool }
        return nil
    }

    public var fileScope: Scope? {
        guard case .trash(let category, _) = source, let root = items.first?.regular?.file.root else { return nil }
        return category.scope(root: root)
    }

    public var canRescanPaths: Bool {
        guard case .trash(let category, _) = source else { return false }
        // The ordinary duplicate picker can change the keeper. Always require a full new
        // comparison before enabling that picker, or keep the exact pair in retry review.
        return category != .copies && category != .explorer
    }

    func dismissing(_ ids: Set<UUID>) -> Self? {
        var kept = self
        kept.items.removeAll { ids.contains($0.id) }
        return kept.items.isEmpty ? nil : kept
    }

    var uninstallBundle: URL? {
        if case .app(let app) = source, !app.reset { return app.url }
        return nil
    }

    var isExplorerQueue: Bool {
        if case .trash(.explorer, false) = source { return true }
        return false
    }

    var isUnattempted: Bool {
        guard !items.isEmpty, items.allSatisfy({ $0.reason == nil }) else { return false }
        switch source {
        case .files: return items.allSatisfy { $0.identity?.count == 32 }
        case .trash(let category, _):
            return items.allSatisfy { $0.regular?.file.url == $0.url && ($0.regular?.keeper != nil) == (category == .copies) }
        case .app(let saved):
            return !saved.reset && saved.executable != nil && saved.bundle?.count == 32
                && items.allSatisfy { $0.identity?.count == 32 }
        case .restore: return false
        }
    }

    public struct QueueFilter: Equatable, Sendable {
        public enum Source: String, CaseIterable, Sendable {
            case all = "All sources", explorer = "Explorer", apps = "Applications", other = "Other cleanup"
        }
        public enum Order: String, CaseIterable, Sendable {
            case original = "Queue order", name = "Filename", size = "Largest first"
        }
        public var search = ""
        public var source = Source.all
        public var order = Order.original
        public init() {}
    }

    public var isAppGroup: Bool {
        if case .app = source { return true }
        return false
    }

    /// Never split an uninstall from its related files by search or sort.
    public func matching(_ filter: QueueFilter) -> Self? {
        let kind: QueueFilter.Source = isAppGroup ? .apps : isExplorerQueue ? .explorer : .other
        guard filter.source == .all || filter.source == kind else { return nil }
        var group = self
        let term = filter.search.trimmingCharacters(in: .whitespacesAndNewlines)
        if !term.isEmpty && !title.localizedStandardContains(term) {
            let matches = items.filter { $0.url.path.localizedStandardContains(term) }
            guard !matches.isEmpty else { return nil }
            if !isAppGroup { group.items = matches }
        }
        guard !isAppGroup, filter.order != .original else { return group }
        group.items.sort { lhs, rhs in
            if filter.order == .size && lhs.estimate != rhs.estimate {
                return (lhs.estimate ?? -1) > (rhs.estimate ?? -1)
            }
            return lhs.url.lastPathComponent.localizedStandardCompare(rhs.url.lastPathComponent) == .orderedAscending
        }
        return group
    }

    public var pages: [Self] {
        stride(from: 0, to: count, by: BulkCleanup.batchLimit).map { start in
            var page = self
            page.items = Array(items.dropFirst(start).prefix(BulkCleanup.batchLimit))
            return page
        }
    }

    public func selecting(_ id: UUID) -> Self? {
        guard let item = items.first(where: { $0.id == id }) else { return nil }
        var selection = self
        selection.items = [item]
        return selection
    }

    private static func skipped(_ results: [ActivityRecord], kind: ActivityRecord.Kind) -> [String: ActivityRecord] {
        var byPath = [String: ActivityRecord]()
        for result in results where result.kind == kind && result.failed && result.fileUseFailure != nil {
            if let path = result.detail { byPath[path] = result }
        }
        return byPath
    }

    private init?(source: Source, failures: [String: ActivityRecord]?, selection: [ToolItem] = [],
                  app: InstalledApp? = nil, receipts: [TrashRecovery] = [], regular: [TrashRetry] = []) {
        var items = [Item]()
        var first = Date.distantFuture
        func append(_ url: URL, identity: Data? = nil, receiptID: UUID? = nil, hint: TrashRetry? = nil) {
            // A nil failure map captures unattempted identities, never a failed or approved action.
            let failure = failures?[url.path]
            guard failures == nil || failure?.fileUseFailure != nil else { return }
            first = min(first, failure?.date ?? .now)
            items.append(Item(id: failure?.id ?? UUID(), url: url, reason: failure?.fileUseFailure, identity: identity,
                              support: app?.cacheParents[url]?.support, receiptID: receiptID, regular: hint))
        }
        for item in selection {
            if let digest = item.retryIdentity { append(item.url, identity: digest) }
        }
        for file in receipts { append(file.original, receiptID: file.id) }
        for hint in regular { append(hint.file.url, hint: hint) }
        guard !items.isEmpty, Set(items.map(\.id)).count == items.count else { return nil }
        id = UUID()
        self.source = source
        self.items = items
        expires = first.addingTimeInterval(Self.lifetime)
    }

    public static func files(_ tool: Tool, _ selection: [ToolItem], results: [ActivityRecord]?) -> [Self] {
        [Self(source: .files(tool), failures: results.map { skipped($0, kind: .trash) }, selection: selection)].compactMap { $0 }
    }

    public static func trash(_ plan: TrashPlan, smart: Bool = false, results: [ActivityRecord]?) -> [Self] {
        let failures = results.map { skipped($0, kind: .trash) }
        guard failures?.isEmpty != true else { return [] }
        var groups = [TrashRetry.Category: [TrashRetry]]()
        for file in plan.files where failures == nil || failures?[file.url.path] != nil {
            guard let category = plan.retryCategory(for: file),
                  let hint = TrashRetry(file, category: category, plan: plan) else { continue }
            groups[category, default: []].append(hint)
        }
        return groups.compactMap { category, files in
            Self(source: .trash(category, smart: smart), failures: failures, regular: files)
        }.sorted { $0.title < $1.title }
    }

    public static func smart(_ plan: SmartCleanup.Plan, results: [ActivityRecord]?) -> [Self] {
        let tools = plan.sections.flatMap { section -> [Self] in
            switch section.id {
            case .advanced: files(.advanced, section.items.compactMap(\.tool), results: results)
            case .mail: files(.mail, section.items.compactMap(\.tool), results: results)
            case .browser: files(.browser, section.items.compactMap(\.tool), results: results)
            case .xcode: files(.xcode, section.items.compactMap(\.tool), results: results)
            default: []
            }
        }
        return tools + plan.filePlans.flatMap { trash($0, smart: true, results: results) }
    }

    public static func apps(_ plan: AppPlan, results: [ActivityRecord]?) -> [Self] {
        guard results != nil || (!plan.isReset && !plan.isLeftovers) else { return [] }
        let failures = results.map { skipped($0, kind: .trash) }
        let selected = Set(plan.items)
        return plan.apps.compactMap { app in
            let reference = Installation(url: app.url, bundleID: app.bundleID, directory: app.directoryStamp,
                                         plist: app.plistStamp, bundle: app.bundle?.retryIdentity,
                                         owner: app.recoveryOwner, reset: plan.isReset, executable: app.executableStamp)
            let items = ([app.bundle].compactMap { $0 } + app.extras).filter(selected.contains)
            return Self(source: .app(reference), failures: failures, selection: items, app: app)
        }
    }

    public static func restore(_ files: [TrashRecovery], results: [ActivityRecord]) -> [Self] {
        [Self(source: .restore, failures: skipped(results, kind: .restore), receipts: files)].compactMap { $0 }
    }

    // Only the most recent failed action for a path can survive. A completed move or
    // resolved receipt retires the skip even if the operation came from another tool.
    static func retained(_ groups: [Self], records: [ActivityRecord], now: Date) -> [Self] {
        guard !groups.isEmpty else { return [] }
        var latest = [String: ActivityRecord]()
        var receipts = [UUID: URL]()
        let resolved = Set(records.compactMap(\.resolvedReceiptID))
        for record in records {
            if let receipt = record.recovery, !resolved.contains(receipt.id) {
                receipts[receipt.id] = receipt.original
            }
            if let path = record.detail, record.kind == .trash || record.kind == .restore, latest[path] == nil {
                latest[path] = record
            }
        }
        var seen = Set<UUID>()
        var groupIDs = Set<UUID>()
        return groups.compactMap { group in
            guard seen.count < 500, group.expires > now, groupIDs.insert(group.id).inserted else { return nil }
            var kept = group
            kept.items = group.items.filter { item in
                guard seen.count < 500, item.reason != nil, let record = latest[item.url.path], record.failed, record.id == item.id,
                      record.date <= now, group.expires <= record.date.addingTimeInterval(lifetime) else { return false }
                if case .restore = group.source {
                    guard record.kind == .restore, let id = item.receiptID, receipts[id] == item.url else { return false }
                } else if case .trash(let category, _) = group.source {
                    guard record.kind == .trash, let hint = item.regular, hint.file.url == item.url,
                          (hint.keeper != nil) == (category == .copies) else { return false }
                } else if record.kind != .trash || item.identity?.count != 32 { return false }
                return seen.insert(item.id).inserted
            }
            return kept.items.isEmpty ? nil : kept
        }
    }

    /// Inspect just the skipped paths. This result has no selection and never authorizes a move.
    public func rescan(home: URL, ignoring ignored: IgnoreList, smartFolders: [URL]) throws -> Report? {
        guard canRescanPaths, expires > .now, case .trash(let category, let smart) = source else { return nil }
        return try TrashRetry.inventory(items.compactMap(\.regular), category: category, home: home, ignored: ignored,
                                        smart: smart, folders: smartFolders, requireSameFile: false, now: .now)
    }

    /// Rebuild a review for the skipped subset. All move-time checks still apply.
    public func review(ignoring ignored: IgnoreList, history: ActivityHistory?, applications: Applications,
                       isRunning: @Sendable (String) -> Bool, isKnown: @Sendable (String) -> Bool,
                       xcodeIsBusy: @Sendable () -> Bool = XcodeStorage.isBusy, smartFolders: [URL] = [],
                       now: @escaping @Sendable () -> Date = { .now }) throws -> Review? {
        try Task.checkCancellation()
        guard expires > .now else { return nil }
        switch source {
        case .trash(let category, let smart):
            let hints = items.compactMap(\.regular)
            guard let report = try TrashRetry.inventory(hints, category: category, home: applications.home,
                                                       ignored: ignored, smart: smart, folders: smartFolders,
                                                       requireSameFile: true, now: now()) else { return nil }
            let files = report.files + report.groups.flatMap { category == .copies ? Array($0.files.dropFirst()) : $0.files }
            if category == .explorer {
                guard !files.isEmpty else { return nil }
                let retained = Set(files.map(\.url))
                let checks = Dictionary(uniqueKeysWithValues: hints.filter { retained.contains($0.file.url) }.map { ($0.file.url, $0.file) })
                return .trash(TrashPlan(explorer: files, home: applications.home, checks: checks), smart: false)
            }
            guard var plan = TrashPlan(report: report, selection: Set(files.map(\.url))) else { return nil }
            for hint in hints {
                plan.retryChecks[hint.file.url] = hint.file
                if let kept = hint.keeper { plan.retryChecks[kept.url] = kept }
            }
            return .trash(plan, smart: smart)
        case .files(let tool):
            if tool == .xcode && xcodeIsBusy() { return nil }
            let home = applications.home
            let advanced = AdvancedStorage(home: home, now: now)
            let models = AIStorage(home: home, now: now)
            let mail = MailDownloads(home: home, now: now)
            let leftovers = tool == .leftovers
                ? try Leftovers(apps: applications).scan(ignoring: ignored, isKnown: isKnown).items : []
            var fresh = [ToolItem]()
            for item in items where !ignored.overlaps(item.url) {
                try Task.checkCancellation()
                guard item.url.isFileURL, item.url.standardizedFileURL == item.url,
                      URL(filePath: item.url.path, directoryHint: item.url.hasDirectoryPath ? .isDirectory : .notDirectory) == item.url,
                      item.url.pathComponents.starts(with: home.pathComponents) else { continue }
                let candidate: ToolItem?
                switch tool {
                case .advanced: candidate = try advanced.retryCandidate(item.url, ignoring: ignored, isRunning: isRunning)
                case .ai: candidate = try models.retryCandidate(item.url, isRunning: isRunning)
                case .mail: candidate = try mail.retryCandidate(item.url, ignoring: ignored, isRunning: isRunning)
                case .leftovers: candidate = leftovers.first(where: item.matches)
                case .browser: candidate = try BrowserStorage(home: home).retryCandidate(item.url, isRunning: isRunning)
                case .xcode: candidate = try XcodeStorage(home: home).retryCandidate(item.url, now: now())
                }
                if let candidate, item.matches(candidate) { fresh.append(candidate) }
            }
            try Task.checkCancellation()
            guard !fresh.isEmpty, Set(fresh.map(\.url)).count == fresh.count else { return nil }
            return .files(tool, fresh)
        case .app(let app):
            return try reviewApp(app, ignoring: ignored, in: applications, isRunning: isRunning)
        case .restore:
            guard let history else { return nil }
            let ids = Set(items.compactMap(\.receiptID))
            let sessions = try RecoverySession.review(history, cleanupID: nil, ignoring: ignored, receiptIDs: ids)
            let ready = sessions.flatMap(\.items).compactMap(\.ready)
            guard !ready.isEmpty, Set(ready.map(\.destinationKey)).count == ready.count else { return nil }
            return .restore(TrashRecovery.restoreOrder(ready))
        }
    }

    private func reviewApp(_ saved: Installation, ignoring ignored: IgnoreList, in apps: Applications,
                           isRunning: (String) -> Bool) throws -> Review? {
        let url = saved.url
        let bundleOnly = isUnattempted && items.count == 1 && items[0].url == url
        guard url.isFileURL, url.pathExtension.lowercased() == "app", !url.lastPathComponent.hasPrefix("."),
              apps.roots.contains(where: { $0.appending(component: url.lastPathComponent, directoryHint: .isDirectory) == url }),
              !Applications.isReserved(saved.bundleID),
              bundleOnly || Leftovers(apps: apps).permitted(saved.bundleID) || CleanupRules.desktopApp(saved.bundleID) != nil,
              !ignored.overlaps(url) else { return nil }
        let app = InstalledApp.retryReference(url: url, bundleID: saved.bundleID, directory: saved.directory,
                                              plist: saved.plist, executable: saved.executable)
        guard !app.isRunning(isRunning) else { return nil }
        let fresh: InstalledApp
        if saved.reset || items.contains(where: { $0.url == url }) {
            guard apps.stillInstalled(app), let current = apps.inspect(url) else { return nil }
            fresh = try apps.prepare(current, ignoring: ignored)
            guard let identity = saved.bundle, fresh.bundle?.retryIdentity == identity,
                  fresh.recoveryOwner == saved.owner else { return nil }
        } else {
            // Never offer to uninstall a replacement, even one with an identical bundle identifier.
            guard let removal = try apps.removals(since: [app], current: apps.scan().apps, ignoring: ignored).first,
                  removal.isCurrent(in: apps), !ignored.overlaps(removal.url),
                  try saved.owner?.matches(removal.url, home: apps.home) != false else { return nil }
            fresh = try apps.prepare(removal, ignoring: ignored)
        }
        guard fresh.blocked == nil, !fresh.isRunning(isRunning),
              !fresh.sharedData || bundleOnly
        else { return nil }
        let extras = (saved.reset ? fresh.resettable : fresh.extras).filter { item in
            guard let previous = items.first(where: { $0.matches(item) }) else { return false }
            guard apps.inCacheRoot(item.url) else { return true }
            guard let stamp = previous.support, let support = directoryInfo(apps.supportRoot(of: item.url)) else { return false }
            return TrashRecovery.sameObject(stamp, support)
        }
        guard let plan = AppPlan([fresh], extras: Set(extras.map(\.url)), reset: saved.reset),
              plan.items.allSatisfy({ candidate in items.contains { $0.matches(candidate) } }),
              !plan.conflicts(with: ignored) else { return nil }
        return .app(plan)
    }
}

extension CleanupRetry {
    /// Only a single, freshly reconstructed selection may offer a quit. Batches,
    /// app removal and recovery keep their per-item checks and never quit anything.
    public func checkedReview(ignoring ignored: IgnoreList, history: ActivityHistory?, applications: Applications,
                              isRunning: @Sendable (String) -> Bool, isKnown: @Sendable (String) -> Bool,
                              xcodeIsBusy: @Sendable () -> Bool, smartFolders: [URL]) throws
        -> (review: Review, blocker: CleanupBlocker?)? {
        let home = applications.home
        let browser = items.count == 1 && tool == .browser
            ? BrowserStorage(home: home).browser(for: items[0].url) : nil
        // Inspect a running browser's cache only for a possible handoff. It cannot
        // be moved until the real browser and open-file checks both pass.
        let runningIDs = browser?.bundleIDs.filter(isRunning) ?? []
        guard let review = try review(ignoring: ignored, history: history, applications: applications,
            isRunning: { id in !runningIDs.contains(id) && isRunning(id) }, isKnown: isKnown,
            xcodeIsBusy: xcodeIsBusy, smartFolders: smartFolders) else { return nil }
        guard items.count == 1 else { return (review, nil) }
        let blocker: CleanupBlocker?
        switch review {
        case .trash(let plan, _):
            guard let file = plan.files.first, file.isCurrent() else { return nil }
            blocker = try FileUseChecks.blocker(at: file.url, regularFile: true)
            guard file.isCurrent(), plan.keepers[file.url]?.isCurrent() != false else { return nil }
        case .files(let tool, let files):
            guard let file = files.first else { return nil }
            let subject = tool == .mail ? file.url.deletingLastPathComponent() : file.url
            let locks = tool == .ai ? try AIStorage(home: home).retryLocks(for: subject) : nil
            blocker = try FileUseChecks.blocker(at: subject, regularFile: !subject.hasDirectoryPath, locks: locks)
            guard file.isCurrent() else { return nil }
            if !runningIDs.isEmpty {
                guard let blocker, runningIDs == [blocker.bundleID] else { throw FileUseFailure.browserRunning }
            }
            if tool == .xcode && (blocker != nil || xcodeIsBusy()) { throw FileUseFailure.buildBusy }
        case .app, .restore: return (review, nil)
        }
        try FileUseChecks.checkCancellation()
        if let blocker, ignored.overlaps(blocker.url) { throw FileUseFailure.inUse }
        return (review, blocker)
    }
}

extension ActivityHistory {
    private func reminderGroup(_ id: UUID) -> CleanupRetry? {
        (cleanupRetries + remaining.flatMap(\.groups)).first { $0.items.contains { $0.id == id } }
    }

    public func hasReminder(_ id: UUID) -> Bool { reminderGroup(id) != nil }

    /// Inspect one live reminder. Never return a plan, blocker or authorization to the caller.
    public func checkReadiness(of id: UUID, ignoring ignored: IgnoreList, applications: Applications,
                               isRunning: @Sendable (String) -> Bool, isKnown: @Sendable (String) -> Bool,
                               xcodeIsBusy: @Sendable () -> Bool, smartFolders: [URL]) throws -> Bool {
        try FileUseChecks.checkCancellation()
        guard let group = reminderGroup(id),
              let single = group.selecting(id), let item = single.items.first else { return false }
        // Related data cannot be checked independently before its bundle has moved.
        if let bundle = group.uninstallBundle, bundle != item.url, group.items.contains(where: { $0.url == bundle }) {
            return false
        }
        guard let result = try single.checkedReview(ignoring: ignored, history: self, applications: applications,
            isRunning: isRunning, isKnown: isKnown, xcodeIsBusy: xcodeIsBusy, smartFolders: smartFolders),
              result.review.count == 1 else { return false }
        guard result.blocker == nil else { throw FileUseFailure.inUse }
        switch result.review {
        case .app(let plan):
            guard let file = plan.items.first, file.url == item.url else { return false }
            try FileUseChecks.requireIdle(file.url, regularFile: !file.url.hasDirectoryPath)
            guard file.isCurrent(), !plan.apps.contains(where: { $0.isRunning(isRunning) }) else { return false }
        case .restore(let receipts):
            guard let receipt = receipts.first, receipt.original == item.url else { return false }
            try FileUseChecks.requireIdle(receipt.trashed, regularFile: !receipt.isFolder)
            guard receipt.unavailableReason(ignoring: ignored) == nil else { return false }
        case .files, .trash: break // checkedReview already probes the file or containing cache and its locks.
        }
        try FileUseChecks.checkCancellation()
        return single.expires > .now
    }
}
