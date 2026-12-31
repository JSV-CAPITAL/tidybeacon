import Foundation

extension AdvancedStorage {
    public struct CacheHistory: Identifiable, Sendable {
        public let id: URL
        public let label: String
        public let app: String
        public let date: Date
        public let moved: Int64
        public let restored: Bool
        public let reappeared: Int64?
    }

    // Receipts provide an observation point, never authority for another move.
    func cacheHistory(_ records: [ActivityRecord], ignoring ignored: IgnoreList,
                      isRunning: (String) -> Bool, folder: String? = nil) throws -> [CacheHistory] {
        let restored = Set(records.compactMap(\.restoredID))
        var newest = [URL: ActivityRecord]()
        let time = now()
        for record in records where record.date <= time && time.timeIntervalSince(record.date) <= 30 * 86400 {
            guard let receipt = record.recovery, receipt.ticket.support != nil,
                  receipt.ticket.app != nil, record.date > (newest[receipt.original]?.date ?? .distantPast) else { continue }
            newest[receipt.original] = record
        }
        var observations = [CacheHistory]()
        for rule in CleanupRules.managerApps where folder == nil || rule.folder == folder {
            for cache in rule.caches(in: home) {
                try Task.checkCancellation()
                guard let record = newest[cache.url], let receipt = record.recovery,
                      let owner = receipt.ticket.app, owner.bundleID == rule.bundle,
                      !ignored.overlaps(cache.url), !ignored.overlaps(owner.bundle) else { continue }
                let returned = restored.contains(receipt.id)
                var amount: Int64?
                if !returned, !cache.running(isRunning), safe(cache.url),
                   let info = directoryInfo(cache.url), !TrashRecovery.sameObject(receipt.ticket.file, info),
                   let support = receipt.ticket.support,
                   let root = AppRecovery.inventory(home).cacheSupport(cache.url, contentsAt: cache.url, id: rule.bundle),
                   TrashRecovery.sameObject(support, root),
                   let parent = directoryInfo(cache.url.deletingLastPathComponent()),
                   TrashRecovery.sameObject(receipt.ticket.parent, parent),
                   (try? owner.matches(owner.bundle, home: home)) == true,
                   let size = try? ToolItem.allocatedSize(cache.url),
                   let after = directoryInfo(cache.url), Stamp(after) == Stamp(info) {
                    amount = size
                }
                observations.append(.init(id: cache.url, label: cache.label, app: rule.folder,
                                          date: record.date, moved: receipt.ticket.size, restored: returned,
                                          reappeared: amount))
            }
        }
        return observations.sorted { $0.date > $1.date }
    }
}

public extension SmartCleanup.Entry {
    var rebuildCost: String? {
        guard advancedKind == .app else { return nil }
        switch url.lastPathComponent {
        case "GPUCache": return "Graphics may rebuild on next launch."
        case "Cache_Data": return "Web content may need downloading again."
        default: return "Scripts may recompile on next launch."
        }
    }

    var cacheAdvice: String? {
        guard let cost = rebuildCost else { return nil }
        return (recurring ? "A cache for this app reappeared recently. " : "") + cost
    }
}

extension SmartCleanup.Entry {
    static func preferCache(_ a: Self, _ b: Self) -> Bool {
        func tier(_ item: Self) -> Int {
            guard item.advancedKind == .app else { return 4 }
            return (item.recurring ? 2 : 0) + (item.url.lastPathComponent == "Cache_Data" ? 1 : 0)
        }
        let lhs = tier(a), rhs = tier(b)
        if lhs != rhs { return lhs < rhs }
        if a.bytes != b.bytes { return a.bytes > b.bytes }
        let older = a.tool?.modified ?? .distantFuture, newer = b.tool?.modified ?? .distantFuture
        return older == newer ? a.url.path < b.url.path : older < newer
    }
}
