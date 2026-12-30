import CryptoKit
import Foundation

/// One bounded review page. All members of a displayed exact set have matched bytes,
/// including at least one retained copy when any member is marked.
public struct PhotoOriginals: Sendable {
    typealias Item = PhotoLibrary.Item
    static let maxBytes = 32 * 1024 * 1024
    static let maxReads = 512
    static let budget = 512 * 1024 * 1024

    enum State: Int {
        case pending, checked, protected, oversized, unavailable

        init(_ item: Item) {
            if item.protection != nil { self = .protected }
            else if (item.bytes ?? 0) > maxBytes { self = .oversized }
            else { self = .pending }
        }
    }

    private var sets = [Int: [String]]()
    private var byID = [String: Int]()
    private var digests = [String: Data]()
    private var statuses = [String: State]()

    mutating func add(_ id: String, state: State, digest: Data?, exact: Int?) throws {
        guard statuses[id] == nil, (state == .checked) == (digest?.count == 32), exact == nil || state == .checked
        else { throw PhotoLibrary.Problem.changed }
        statuses[id] = state
        digests[id] = digest
        if let exact {
            sets[exact, default: []].append(id)
            byID[id] = exact
        }
    }

    public func number(_ id: String) -> Int? { byID[id] }
    func reference(_ item: Item) throws -> PhotoDraft.Reference {
        try PhotoDraft.Reference(item, digest: digests[item.id])
    }

    public func checked(_ id: String) -> Bool { digests[id] != nil }

    public func description(for id: String) -> String {
        if let number = number(id) { return "Exact set \(number) · bytes verified" }
        switch statuses[id] {
        case .checked: return "Similar preview · original checked"
        case .protected: return "Original unchecked · protected"
        case .pending: return "Original unchecked · pending"
        case .oversized: return "Original unchecked · over 32 MiB"
        case .unavailable, nil: return "Original unchecked · unavailable"
        }
    }

    public func label(_ group: [PhotoCandidate]) -> String {
        let numbers = group.compactMap { $0.asset.flatMap { number($0.id) } }
        if numbers.isEmpty { return "Similar previews" }
        if numbers.count == group.count && Set(numbers).count == 1 { return "Exact originals" }
        return "Similar previews with exact sets"
    }

    public func mustKeep(_ id: String, selected: Set<String>) -> Bool {
        guard let set = byID[id], !selected.contains(id) else { return false }
        return sets[set]?.allSatisfy { $0 == id || selected.contains($0) } != false
    }

    public func safeExtras(_ proposed: [PhotoCandidate]) -> [PhotoCandidate] {
        var ids = Set(proposed.compactMap { $0.asset?.id }.filter(checked))
        for match in sets.values where match.allSatisfy(ids.contains) {
            ids.remove(match[0])
        }
        return proposed.filter { $0.asset.map { ids.contains($0.id) } == true }
    }

    struct Pass {
        var reads = PhotoOriginals.maxReads
        var remaining = PhotoOriginals.budget

        var canRead: Bool { reads > 0 && remaining >= maxBytes }

        mutating func bytes(_ item: Item, read: @Sendable (Item) async -> Data?) async throws -> Data? {
            try Task.checkCancellation()
            guard canRead, State(item) == .pending else { throw PhotoLibrary.Problem.changed }
            reads -= 1
            let data = await read(item)
            try Task.checkCancellation()
            guard let data, valid(data, for: item) else {
                remaining -= maxBytes // A failed resource can have delivered a partial stream.
                return nil
            }
            remaining -= data.count
            return data
        }
    }

    static func digest(_ bytes: Data) -> Data { Data(SHA256.hash(data: bytes)) }

    private static func valid(_ bytes: Data, for item: Item) -> Bool {
        !bytes.isEmpty && bytes.count <= maxBytes && (item.bytes == nil || item.bytes == Int64(bytes.count))
    }

    func verify(_ reviewed: [Item], selected: Set<String>, read: @Sendable (Item) async -> Data?) async throws {
        guard selected.allSatisfy(checked), Set(reviewed.map(\.id)).isSuperset(of: selected) else {
            throw PhotoLibrary.Problem.selection
        }
        // Check similar originals too. Missing bytes must never downgrade a previous decision.
        func recheck(_ item: Item) async throws -> Data {
            try Task.checkCancellation()
            guard let data = await read(item), Self.valid(data, for: item), Self.digest(data) == digests[item.id]
            else { throw PhotoLibrary.Problem.changed }
            return data
        }
        // A similar image can be kept as the sole representative of an unrelated exact set.
        let touched = Set(selected.compactMap { byID[$0] })
        for item in reviewed where checked(item.id) && byID[item.id].map(touched.contains) != true {
            _ = try await recheck(item)
        }
        for (number, ids) in sets where !selected.isDisjoint(with: ids) {
            guard ids.contains(where: { !selected.contains($0) }) else { throw PhotoLibrary.Problem.selection }
            let members = reviewed.filter { byID[$0.id] == number }
            guard members.count == ids.count else { throw PhotoLibrary.Problem.changed }
            var keeper: Data?
            for item in members {
                let data = try await recheck(item)
                guard keeper == nil || data == keeper else { throw PhotoLibrary.Problem.changed }
                keeper = data
            }
        }
        try Task.checkCancellation()
    }
}
