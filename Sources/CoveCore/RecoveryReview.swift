import Foundation

public struct RecoverySession: Identifiable, Sendable {
    public struct Item: Identifiable, Sendable {
        public let record: ActivityRecord
        public let unavailable: String?
        public var id: UUID { record.id }
        public var ready: TrashRecovery? { unavailable == nil ? record.recovery : nil }
    }

    public let id: UUID?
    public let date: Date
    public private(set) var items = [Item]()

    public static func review(_ history: ActivityHistory, cleanupID: UUID?, ignoring ignored: IgnoreList) throws -> [Self] {
        var sessions = [Self]()
        var indices = [UUID?: Int]()
        var seen = Set(history.records.compactMap(\.resolvedReceiptID))
        for record in history.records {
            try Task.checkCancellation()
            guard record.kind == .trash, !record.failed,
                  cleanupID == nil || record.cleanupID == cleanupID else { continue }
            let reason: String?
            if let receipt = record.recovery {
                guard seen.insert(receipt.id).inserted else { continue }
                reason = receipt.unavailableReason(ignoring: ignored)
            } else {
                reason = "No verified receipt. Check Trash in Finder."
            }
            // History is newest first. Older receipts without a session ID remain ungrouped.
            let index = indices[record.cleanupID] ?? sessions.count
            if index == sessions.count {
                indices[record.cleanupID] = index
                sessions.append(Self(id: record.cleanupID, date: record.date))
            }
            sessions[index].items.append(Item(record: record, unavailable: reason))
        }
        return sessions
    }
}

extension TrashRecovery {
    // Treat case variants as a conflict even if the current volume accepts both.
    public var destinationKey: String { original.path.folding(options: .caseInsensitive, locale: nil) }
}
