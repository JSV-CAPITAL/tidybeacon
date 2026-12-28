import Foundation

/// A saved skip can identify a new review. It never holds a plan, consent or an idle verdict.
public struct CleanupRetry: Identifiable, Sendable, Codable {
    public enum Tool: String, Sendable, Codable {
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

    private struct Installation: Sendable, Codable {
        let url: URL
        let bundleID: String
        let directory: Stamp
        let plist: Stamp
        let bundle: Data?
        let owner: AppRecovery?
        let reset: Bool
    }

    private enum Source: Sendable, Codable {
        case files(Tool)
        case app(Installation)
        case restore
    }

    public struct Item: Identifiable, Sendable, Codable {
        public let id: UUID
        public let url: URL
        public let reason: FileUseFailure
        fileprivate let identity: Data?
        fileprivate let support: Stamp?
        fileprivate let receiptID: UUID?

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
        case .app(let app): app.url.deletingPathExtension().lastPathComponent
        case .restore: "Put Back"
        }
    }

    func dismissing(_ ids: Set<UUID>) -> Self? {
        var kept = self
        kept.items.removeAll { ids.contains($0.id) }
        return kept.items.isEmpty ? nil : kept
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

    private init?(source: Source, failures: [String: ActivityRecord], selection: [ToolItem] = [],
                  app: InstalledApp? = nil, receipts: [TrashRecovery] = []) {
        var items = [Item]()
        var first = Date.distantFuture
        func append(_ url: URL, identity: Data? = nil, receiptID: UUID? = nil) {
            guard let failure = failures[url.path], let reason = failure.fileUseFailure else { return }
            first = min(first, failure.date)
            items.append(Item(id: failure.id, url: url, reason: reason, identity: identity,
                              support: app?.cacheParents[url]?.support, receiptID: receiptID))
        }
        for item in selection {
            if let digest = item.retryIdentity { append(item.url, identity: digest) }
        }
        for file in receipts { append(file.original, receiptID: file.id) }
        guard !items.isEmpty, Set(items.map(\.id)).count == items.count else { return nil }
        id = UUID()
        self.source = source
        self.items = items
        expires = first.addingTimeInterval(Self.lifetime)
    }

    public static func files(_ tool: Tool, _ selection: [ToolItem], results: [ActivityRecord]) -> [Self] {
        [Self(source: .files(tool), failures: skipped(results, kind: .trash), selection: selection)].compactMap { $0 }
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
        let failures = skipped(results, kind: .trash)
        let selected = Set(plan.items)
        return plan.apps.compactMap { app in
            let reference = Installation(url: app.url, bundleID: app.bundleID, directory: app.directoryStamp,
                                         plist: app.plistStamp, bundle: app.bundle?.retryIdentity,
                                         owner: app.recoveryOwner, reset: plan.isReset)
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
                guard seen.count < 500, let record = latest[item.url.path], record.failed, record.id == item.id,
                      record.date <= now, group.expires <= record.date.addingTimeInterval(lifetime) else { return false }
                if case .restore = group.source {
                    guard record.kind == .restore, let id = item.receiptID, receipts[id] == item.url else { return false }
                } else if record.kind != .trash || item.identity?.count != 32 { return false }
                return seen.insert(item.id).inserted
            }
            return kept.items.isEmpty ? nil : kept
        }
    }

    /// Only refresh metadata for the skipped subset. File use is checked again at move time.
    public func review(ignoring ignored: IgnoreList, history: ActivityHistory?, applications: Applications,
                       isRunning: @Sendable (String) -> Bool, isKnown: @Sendable (String) -> Bool,
                       now: @escaping @Sendable () -> Date = { .now }) throws -> Review? {
        try Task.checkCancellation()
        guard expires > .now else { return nil }
        switch source {
        case .files(let tool):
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
                case .advanced: candidate = try advanced.retryCandidate(item.url, isRunning: isRunning)
                case .ai: candidate = try models.retryCandidate(item.url, isRunning: isRunning)
                case .mail: candidate = try mail.retryCandidate(item.url, ignoring: ignored, isRunning: isRunning)
                case .leftovers: candidate = leftovers.first(where: item.matches)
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
        guard url.isFileURL, url.pathExtension.lowercased() == "app", !url.lastPathComponent.hasPrefix("."),
              apps.roots.contains(where: { $0.appending(component: url.lastPathComponent, directoryHint: .isDirectory) == url }),
              Leftovers(apps: apps).permitted(saved.bundleID) || CleanupRules.desktopApp(saved.bundleID) != nil,
              !ignored.overlaps(url) else { return nil }
        let app = InstalledApp.retryReference(url: url, bundleID: saved.bundleID, directory: saved.directory, plist: saved.plist)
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
        guard fresh.blocked == nil, !fresh.sharedData, !fresh.isRunning(isRunning) else { return nil }
        let extras = (saved.reset ? fresh.resettable : fresh.extras).filter { item in
            guard let previous = items.first(where: { $0.matches(item) }) else { return false }
            guard apps.inSupport(item.url) else { return true }
            guard let stamp = previous.support, let support = directoryInfo(apps.supportRoot(of: item.url)) else { return false }
            return TrashRecovery.sameObject(stamp, support)
        }
        guard let plan = AppPlan([fresh], extras: Set(extras.map(\.url)), reset: saved.reset),
              plan.items.allSatisfy({ candidate in items.contains { $0.matches(candidate) } }),
              !plan.conflicts(with: ignored) else { return nil }
        return .app(plan)
    }
}
