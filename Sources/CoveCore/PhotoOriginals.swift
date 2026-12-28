import CryptoKit
import Foundation

/// A preview group can contain several disjoint sets of byte-identical originals.
public struct PhotoOriginals: Sendable {
    typealias Item = PhotoLibrary.Item
    static let maxBytes = 32 * 1024 * 1024
    static let maxReads = 512
    static let budget = 512 * 1024 * 1024

    private struct Match: Sendable {
        let digest: SHA256.Digest
        var ids: [String]
    }

    private var matches = [Match]()
    private var byID = [String: Int]()
    public private(set) var checked = 0
    public private(set) var unavailable = 0
    public private(set) var capped = 0
    public private(set) var protected = 0
    public var count: Int { matches.count }
    public var matchedImages: Int { byID.count }

    public func number(_ id: String) -> Int? { byID[id].map { $0 + 1 } }

    public func label(_ group: [PhotoCandidate]) -> String {
        let numbers = group.compactMap { $0.asset.flatMap { number($0.id) } }
        if numbers.isEmpty { return "Similar previews" }
        if numbers.count == group.count && Set(numbers).count == 1 { return "Exact originals" }
        return "Similar previews with exact sets"
    }

    public func mustKeep(_ id: String, selected: Set<String>) -> Bool {
        guard let index = byID[id], !selected.contains(id) else { return false }
        return matches[index].ids.allSatisfy { $0 == id || selected.contains($0) }
    }

    // Keep a survivor even when the best-looking preview belongs to a different original.
    public func safeExtras(_ proposed: [PhotoCandidate]) -> [PhotoCandidate] {
        var ids = Set(proposed.compactMap { $0.asset?.id })
        for match in matches where match.ids.allSatisfy(ids.contains) {
            ids.remove(match.ids[0])
        }
        return proposed.filter { $0.asset.map { ids.contains($0.id) } == true }
    }

    static func compare(_ groups: [[Item]], maxReads: Int = PhotoOriginals.maxReads, budget: Int = PhotoOriginals.budget,
                        read: @Sendable (Item) async -> Data?) async throws -> Self {
        var result = Self()
        var remaining = budget
        var reads = maxReads
        for group in groups {
            var representatives = [SHA256.Digest: Item]()
            for item in group {
                try Task.checkCancellation()
                guard item.protection == nil else { result.protected += 1; continue }
                guard !item.id.isEmpty, (item.bytes ?? 0) <= maxBytes else {
                    result.unavailable += 1
                    continue
                }
                guard remaining >= maxBytes, reads > 0 else { result.capped += 1; continue }
                reads -= 1
                guard let bytes = await read(item), valid(bytes, for: item) else {
                    remaining -= maxBytes // A failed resource can have delivered a partial stream.
                    result.unavailable += 1
                    continue
                }
                remaining -= bytes.count
                let hash = SHA256.hash(data: bytes)
                guard let first = representatives[hash] else {
                    representatives[hash] = item
                    result.checked += 1
                    continue
                }
                guard remaining >= maxBytes, reads > 0 else { result.capped += 1; continue }
                reads -= 1
                guard let original = await read(first), valid(original, for: first) else {
                    remaining -= maxBytes
                    result.unavailable += 1
                    continue
                }
                remaining -= original.count
                guard original == bytes, first.id != item.id, first.isScreenshot == item.isScreenshot else {
                    result.unavailable += 1
                    continue
                }
                result.checked += 1
                let index = result.byID[first.id] ?? result.matches.count
                if index == result.matches.count {
                    result.byID[first.id] = index
                    result.matches.append(Match(digest: hash, ids: [first.id]))
                }
                result.matches[index].ids.append(item.id)
                result.byID[item.id] = index
            }
        }
        try Task.checkCancellation()
        return result
    }

    static func valid(_ bytes: Data, for item: Item) -> Bool {
        !bytes.isEmpty && bytes.count <= maxBytes && (item.bytes == nil || item.bytes == Int64(bytes.count))
    }

    func verify(_ reviewed: [Item], selected: Set<String>, read: @Sendable (Item) async -> Data?) async throws {
        let items = Dictionary(uniqueKeysWithValues: reviewed.map { ($0.id, $0) })
        for match in matches where !selected.isDisjoint(with: match.ids) {
            guard match.ids.contains(where: { !selected.contains($0) }) else { throw PhotoLibrary.Problem.selection }
            var keeper: Data?
            for id in match.ids {
                try Task.checkCancellation()
                guard let item = items[id], let data = await read(item), Self.valid(data, for: item),
                      SHA256.hash(data: data) == match.digest, keeper == nil || data == keeper
                else { throw PhotoLibrary.Problem.changed }
                keeper = data
            }
        }
        try Task.checkCancellation()
    }
}
