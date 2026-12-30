import Foundation

/// A position and provisional choices only. No index, media or removal approval in the draft.
public struct PhotoDraft: Identifiable, Sendable {
    struct Reference: Codable, Sendable, Equatable {
        let key: Data
        let revision: Data

        init(_ item: PhotoLibrary.Item, digest: Data?) throws {
            key = PhotoDraft.key(item.id)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            revision = PhotoOriginals.digest(try encoder.encode(item) + (digest ?? Data()))
        }

        var valid: Bool { key.count == 32 && revision.count == 32 }
    }

    struct Mark: Codable, Sendable {
        let target, keeper: Reference
        let exact: Bool
    }

    struct Record: Codable, Sendable {
        var version = 1
        let session: UUID
        let saved: Date
        let dates: Range<Date>?
        var examined, checked: Int
        var filter: PhotoFilter
        var page: Int
        var marks: [Mark]
        var excluded: Set<Data>

        var valid: Bool {
            guard version == 1, (0...100_000_000).contains(examined), (0...examined).contains(checked),
                  (0...examined / PhotoPage.size).contains(page), (0...1_000_000).contains(filter.minimumMiB),
                  [dates, filter.dates].allSatisfy({ $0?.isEmpty != true }),
                  marks.count <= min(checked, PhotoPage.selectionLimit),
                  excluded.allSatisfy({ $0.count == 32 }) else { return false }
            let targets = Set(marks.map(\.target.key))
            return targets.count == marks.count && targets.isDisjoint(with: excluded) && marks.allSatisfy {
                $0.target.valid && $0.keeper.valid && !targets.contains($0.keeper.key) && !excluded.contains($0.keeper.key)
            }
        }
    }

    let record: Record
    let stamp: Stamp
    public var id: UUID { record.session }
    public var count: Int { record.marks.count }
    public var examined: Int { record.examined }
    public var excluded: Int { record.excluded.count }
    public var expires: Date { record.saved + 604_800 }

    static func key(_ id: String) -> Data { PhotoOriginals.digest(Data(id.utf8)) }
}

extension Scanner {
    private var photoFile: SupportFile { SupportFile(home: home, filename: "PhotoDraft.json") }

    func readPhotoDraft(now: Date = .now) throws -> PhotoDraft? {
        let (stamp, data) = try photoFile.read()
        guard let stamp else { return nil }
        guard let data, let record = try? JSONDecoder().decode(PhotoDraft.Record.self, from: data),
              record.valid else { throw SupportFile.Failure.storage }
        guard (0..<604_800).contains(now.timeIntervalSince(record.saved)) else {
            try photoFile.forget(stamp)
            return nil
        }
        return PhotoDraft(record: record, stamp: stamp)
    }

    public func photoDraft() async throws -> PhotoDraft? { try readPhotoDraft() }

    public func forgetPhotoDraft(_ draft: PhotoDraft?) async throws {
        if let draft { try photoFile.forget(draft.stamp); return }
        let (stamp, data) = try photoFile.read()
        guard let stamp else { return }
        if let data, let record = try? JSONDecoder().decode(PhotoDraft.Record.self, from: data),
           record.valid { throw SupportFile.Failure.stale }
        try photoFile.forget(stamp)
    }

    func writePhotoDraft(_ record: PhotoDraft.Record, replacing draft: PhotoDraft?) throws -> PhotoDraft {
        guard record.valid else { throw PhotoLibrary.Problem.changed }
        let stamp = try photoFile.write(JSONEncoder().encode(record), replacing: draft?.stamp)
        return PhotoDraft(record: record, stamp: stamp)
    }

    // Fence off the entire approved batch *before* PhotoKit can see the request.
    // A crash or ambiguous completion leaves the same exclusions as a successful submission.
    func excludeSubmittedPhotos(_ ids: Set<String>, session: UUID, filter: PhotoFilter, page: Int,
                                examined: Int, checked: Int) throws {
        guard let draft = try readPhotoDraft() else { return }
        var record = draft.record
        let submitted = Set(ids.map(PhotoDraft.key))
        guard submitted.isDisjoint(with: record.excluded) else { throw PhotoLibrary.Problem.changed }
        record.excluded.formUnion(submitted)
        if record.session == session {
            record.marks.removeAll()
            record.filter = filter
            record.page = page
            record.examined = examined
            record.checked = checked
        } else {
            let blocked = record.excluded
            record.marks.removeAll { blocked.contains($0.target.key) || blocked.contains($0.keeper.key) }
        }
        _ = try writePhotoDraft(record, replacing: draft)
    }
}
