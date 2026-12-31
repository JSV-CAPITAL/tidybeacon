import Foundation

/// Review hints only. The journal stores them before any move. Activity retires
/// attempts by path even if a different tool performed the move.
public struct BulkCleanup: Codable, Identifiable, Sendable {
    public static let batchLimit = 100
    public static let capacity = 4_096
    public static let explorerCapacity = 8_192
    public let id: UUID
    public let date: Date
    public let planned: Int
    public private(set) var groups: [CleanupRetry]
    public private(set) var completed = 0
    public private(set) var blocked = 0
    public private(set) var uncertain = 0
    public private(set) var dismissed = 0
    public var remaining: Int { groups.reduce(0) { $0 + $1.count } }

    public var estimate: (bytes: Int64, unknown: Int) {
        var total: Int64 = 0, unknown = 0
        for group in groups {
            for item in group.items {
                if let size = item.estimate, size <= Int64.max - total { total += size }
                else { unknown += 1 }
            }
        }
        return (total, unknown)
    }

    public init(groups: [CleanupRetry], planned: Int) throws {
        id = UUID()
        date = .now
        self.planned = planned
        self.groups = groups
        guard valid(at: date) else { throw SupportFile.Failure.stale }
    }

    func valid(at now: Date) -> Bool {
        guard (0..<604_800).contains(now.timeIntervalSince(date)), (1...Self.explorerCapacity).contains(planned),
              planned <= Self.capacity || groups.allSatisfy(\.isExplorerQueue),
              (0...planned).contains(completed), (0...planned).contains(blocked), (0...planned).contains(uncertain),
              !groups.isEmpty, (0...planned).contains(dismissed),
              remaining + completed + blocked + uncertain + dismissed == planned,
              groups.allSatisfy({ $0.isUnattempted && $0.expires > now }),
              Set(groups.map(\.id)).count == groups.count else { return false }
        let items = groups.flatMap(\.items)
        return Set(items.map(\.id)).count == remaining && Set(items.map { $0.url.path }).count == remaining
    }

    func dismissing(_ selection: UUID) -> Self? {
        guard selection != id else { return nil }
        var next = self
        next.groups = groups.compactMap { group in
            if group.items.contains(where: { $0.id == selection && $0.url == group.uninstallBundle }) {
                return nil
            }
            return group.dismissing([selection])
        }
        next.dismissed += remaining - next.remaining
        return next.groups.isEmpty ? nil : next
    }

    func advancing(_ entries: [ActivityRecord], pending: InterruptedCleanup.Review?) -> Self? {
        var next = self
        var outcomes = [String: Bool]()
        for entry in entries where entry.kind == .trash {
            if let path = entry.detail { outcomes[path] = !entry.failed }
        }
        var retired = Set<UUID>()
        for group in groups {
            // A failed or unresolved bundle cannot leave related files queued independently.
            let blockedBundle = group.uninstallBundle.map {
                outcomes[$0.path] == false || (outcomes[$0.path] == nil && pending?.path == $0.path)
            } ?? false
            for item in group.items {
                if let success = outcomes[item.url.path] {
                    if success { next.completed += 1 } else { next.blocked += 1 }
                } else if pending?.path == item.url.path {
                    if pending?.outcome == .atSource { next.blocked += 1 } else { next.uncertain += 1 }
                } else if blockedBundle {
                    next.blocked += 1
                } else { continue }
                retired.insert(item.id)
            }
        }
        next.groups = groups.compactMap { $0.dismissing(retired) }
        return next.groups.isEmpty ? nil : next
    }
}
