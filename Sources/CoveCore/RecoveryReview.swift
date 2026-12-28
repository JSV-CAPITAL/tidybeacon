import Foundation

public struct RecoverySession: Identifiable, Sendable {
    public struct Item: Identifiable, Sendable {
        public let record: ActivityRecord
        public let unavailable: String?
        public let requiresBundle: UUID?
        public var id: UUID { record.id }
        public var ready: TrashRecovery? { unavailable == nil ? record.recovery : nil }
    }

    public let id: UUID?
    public let date: Date
    public private(set) var items = [Item]()

    // Link each group to one visible row. After a partial restore, only the remaining
    // verified files participate. No prior selection or approval is reused.
    public var appGroups: [UUID: [TrashRecovery]] {
        var groups = [UUID: [TrashRecovery]]()
        let ready = items.compactMap(\.ready).filter { $0.application != nil }
        for entries in Dictionary(grouping: ready, by: \.application).values {
            let ordered = TrashRecovery.restoreOrder(entries)
            guard let first = ordered.first, ordered.allSatisfy({ $0.ticket.app == first.ticket.app }),
                  Set(ordered.map(\.destinationKey)).count == ordered.count else { continue }
            groups[first.id] = ordered
        }
        return groups
    }

    public static func review(_ history: ActivityHistory, cleanupID: UUID?, ignoring ignored: IgnoreList,
                              receiptIDs: Set<UUID>? = nil) throws -> [Self] {
        var sessions = [Self]()
        var indices = [UUID?: Int]()
        var seen = Set(history.records.compactMap(\.resolvedReceiptID))
        // Process bundles first so a selected app and its files can be reviewed together.
        let moves = history.records.filter { record in
            guard record.kind == .trash, !record.failed, cleanupID == nil || record.cleanupID == cleanupID else { return false }
            guard let receiptIDs else { return true }
            return record.recovery.map { receiptIDs.contains($0.id) } == true
        }
        var bundles = [UUID: [URL: TrashRecovery]]()
        var reasons = [UUID: String]()
        for row in moves {
            guard let group = row.cleanupID, let app = row.recovery, app.isAppBundle, !seen.contains(app.id) else { continue }
            try Task.checkCancellation()
            if let reason = app.unavailableReason(ignoring: ignored) {
                reasons[row.id] = reason
            } else {
                bundles[group, default: [:]][app.original] = app
            }
        }
        for record in moves {
            try Task.checkCancellation()
            var dependency: UUID?
            let reason: String?
            if let receipt = record.recovery {
                guard seen.insert(receipt.id).inserted else { continue }
                if let group = record.cleanupID, let owner = receipt.ticket.app {
                    if receipt.isAppBundle {
                        reason = reasons[record.id]
                    } else if let bundle = bundles[group]?[owner.bundle], bundle.ticket.app == owner {
                        dependency = bundle.id
                        reason = receipt.unavailableReason(ignoring: ignored, accompanying: owner)
                    } else {
                        reason = receipt.unavailableReason(ignoring: ignored)
                    }
                } else {
                    reason = receipt.unavailableReason(ignoring: ignored)
                }
            } else {
                reason = "No verified receipt. Check Trash in Finder."
            }
            // History is newest first. Older receipts without a session ID remain ungrouped.
            let index = indices[record.cleanupID] ?? sessions.count
            if index == sessions.count {
                indices[record.cleanupID] = index
                sessions.append(Self(id: record.cleanupID, date: record.date))
            }
            sessions[index].items.append(Item(record: record, unavailable: reason, requiresBundle: dependency))
        }
        return sessions
    }
}

extension TrashRecovery {
    // Treat case variants as a conflict even if the current volume accepts both.
    public var destinationKey: String { original.path.folding(options: .caseInsensitive, locale: nil) }
}
