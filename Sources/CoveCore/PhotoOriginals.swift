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
    private var digests = [String: SHA256.Digest]()
    private var unavailableIDs = Set<String>()
    private var cappedIDs = Set<String>()
    private var protectedIDs = Set<String>()
    public var checked: Int { digests.count }
    public var unavailable: Int { unavailableIDs.count }
    public var capped: Int { cappedIDs.count }
    public var protected: Int { protectedIDs.count }
    public var unchecked: Int { unavailable + capped + protected }
    public private(set) var totalChecked = 0
    public private(set) var totalUnchecked = 0
    public var count: Int { matches.count }
    public var matchedImages: Int { byID.count }

    public func number(_ id: String) -> Int? { byID[id].map { $0 + 1 } }

    public func description(for id: String) -> String {
        if let number = number(id) { return "Exact set \(number) · bytes verified" }
        if digests[id] != nil { return "Similar preview · original checked" }
        if protectedIDs.contains(id) { return "Original unchecked · protected" }
        if cappedIDs.contains(id) { return "Original unchecked · scan limit" }
        return "Original unchecked · unavailable"
    }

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
        var ids = Set(proposed.compactMap { $0.asset?.id }.filter { digests[$0] != nil })
        for match in matches where match.ids.allSatisfy(ids.contains) {
            ids.remove(match.ids[0])
        }
        return proposed.filter { $0.asset.map { ids.contains($0.id) } == true }
    }

    // A continuation keeps past checks only for whole, revalidated groups. Never split a keeper set.
    private func retained(in groups: [[Item]]) throws -> Self {
        let ids = Set(groups.lazy.flatMap { $0.map(\.id) })
        var result = Self()
        result.digests = digests.filter { ids.contains($0.key) }
        result.unavailableIDs = unavailableIDs.intersection(ids)
        result.cappedIDs = cappedIDs.intersection(ids)
        result.protectedIDs = protectedIDs.intersection(ids)
        for match in matches where !ids.isDisjoint(with: match.ids) {
            guard match.ids.allSatisfy(ids.contains) else { throw PhotoLibrary.Problem.changed }
            for id in match.ids { result.byID[id] = result.matches.count }
            result.matches.append(match)
        }
        return result
    }

    static func compare(_ groups: [[Item]], continuing previous: Self? = nil,
                        maxReads: Int = PhotoOriginals.maxReads, budget: Int = PhotoOriginals.budget,
                        read: @Sendable (Item) async -> Data?) async throws -> Self {
        var result = try previous?.retained(in: groups) ?? Self()
        let retainedChecked = result.checked, retainedUnchecked = result.unchecked
        var remaining = budget
        var reads = maxReads
        for group in groups {
            var representatives = [SHA256.Digest: Item]()
            for item in group {
                try Task.checkCancellation()
                if let digest = result.digests[item.id] {
                    representatives[digest] = item
                    continue
                }
                if result.unavailableIDs.contains(item.id) || result.cappedIDs.contains(item.id) { continue }
                guard item.protection == nil else { result.protectedIDs.insert(item.id); continue }
                guard !item.id.isEmpty, (item.bytes ?? 0) <= maxBytes else {
                    result.unavailableIDs.insert(item.id)
                    continue
                }
                guard remaining >= maxBytes, reads > 0 else { result.cappedIDs.insert(item.id); continue }
                reads -= 1
                guard let bytes = await read(item), valid(bytes, for: item) else {
                    remaining -= maxBytes // A failed resource can have delivered a partial stream.
                    result.unavailableIDs.insert(item.id)
                    continue
                }
                remaining -= bytes.count
                let hash = SHA256.hash(data: bytes)
                guard let first = representatives[hash] else {
                    representatives[hash] = item
                    result.digests[item.id] = hash
                    continue
                }
                guard remaining >= maxBytes, reads > 0 else { result.cappedIDs.insert(item.id); continue }
                reads -= 1
                guard let original = await read(first), valid(original, for: first) else {
                    remaining -= maxBytes
                    result.unavailableIDs.insert(item.id)
                    continue
                }
                remaining -= original.count
                if original != bytes && previous?.digests[first.id] != nil { throw PhotoLibrary.Problem.changed }
                guard original == bytes, first.id != item.id, first.isScreenshot == item.isScreenshot else {
                    result.unavailableIDs.insert(item.id)
                    continue
                }
                result.digests[item.id] = hash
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
        result.totalChecked = (previous?.totalChecked ?? 0) + result.checked - retainedChecked
        result.totalUnchecked = (previous?.totalUnchecked ?? 0) + result.unchecked - retainedUnchecked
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
