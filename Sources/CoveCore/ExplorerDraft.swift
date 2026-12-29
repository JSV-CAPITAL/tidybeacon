import CryptoKit
import Foundation

/// An explicitly saved folder review. All marked files are hints, never permissions.
public struct ExplorerDraft: Sendable, Identifiable {
    fileprivate struct Record: Codable, Sendable {
        var version = 2
        let id: UUID
        let date: Date
        let folder: URL
        let root: Stamp
        let rules: Data
        let start: ExplorerFolderReview.Checkpoint
        let marks: [TrashRetry.Reference]
        let category: String
        let minimumBytes: Int64
        let minimumDays: Int
        let search: String
        let order: ExplorerFolderReview.Order?
        let page: Int?
        let anchor: URL?
        let batchSize: Int?

        func valid(in home: URL) -> Bool {
            guard version == 1 || version == 2, rules.count == 32,
                  version == 1 || (order != nil && page != nil && batchSize != nil),
                  (1...50_000).contains(batchSize ?? 50_000),
                  (0...10_000_000).contains(page ?? 0),
                  folder == URL(filePath: folder.path, directoryHint: .isDirectory),
                  folder.standardizedFileURL == folder, !folder.path.contains("\0"),
                  folder.pathComponents.starts(with: home.pathComponents),
                  folder.pathComponents.count > home.pathComponents.count,
                  (0...1_000_000).contains(start.batches), (0...1_000_000_000).contains(start.examined),
                  (0...1_000_000_000).contains(start.ignored), (0...start.examined).contains(start.eligible),
                  (0...start.examined).contains(start.excluded), (0...start.examined).contains(start.skipped),
                  (0...start.skipped).contains(start.denied), start.bytes >= 0,
                  (start.batches == 0) == start.positions.isEmpty, start.positions.count <= 80,
                  start.positions.isEmpty || (start.positions.first?.directory == root && start.positions[0].count > 0),
                  start.positions.allSatisfy({ (0...1_000_000).contains($0.count) && $0.prefix.count == 32 && !$0.moved }),
                  start.positions.reduce(0, { $0 + $1.count }) <= 1_000_000,
                  search.utf8.count <= 1024, !search.contains("\0"), [0, 10_000_000, 100_000_000, 1_000_000_000].contains(minimumBytes),
                  [0, 30, 90, 365].contains(minimumDays),
                  [Downloads.Category.all, .documents, .images, .media].contains(where: { $0.rawValue == category }),
                  marks.count <= BulkCleanup.capacity, Set(marks.map(\.url)).count == marks.count else { return false }
            if let anchor {
                guard anchor == URL(filePath: anchor.path, directoryHint: .notDirectory),
                      anchor.standardizedFileURL == anchor, !anchor.path.contains("\0"),
                      anchor.pathComponents.starts(with: folder.pathComponents),
                      anchor.pathComponents.count > folder.pathComponents.count else { return false }
            }
            return marks.allSatisfy { ref in
                let kind = SpaceCategory.file(ref.url.pathExtension.lowercased())
                return ref.root == folder && (kind == .documents || kind == .media)
                    && ref.directory.device == root.device && ref.directory.inode == root.inode
                    && ref.directory.birth == root.birth && ref.directory.birthNanos == root.birthNanos
                    && ref.url == URL(filePath: ref.url.path, directoryHint: .notDirectory)
                    && ref.url.standardizedFileURL == ref.url && !ref.url.path.contains("\0")
                    && ref.url.pathComponents.starts(with: folder.pathComponents)
                    && ref.url.pathComponents.count > folder.pathComponents.count
            }
        }
    }

    fileprivate let record: Record
    fileprivate let stamp: Stamp
    public var id: UUID { record.id }
    public var folder: URL { record.folder }
    public var expires: Date { record.date + 604_800 }
    public var count: Int { record.marks.count }
    public var order: ExplorerFolderReview.Order { record.order ?? .largest }
    public var page: Int { record.page ?? 0 }
    public var anchor: URL? { record.anchor }
    public var category: Downloads.Category { Downloads.Category(rawValue: record.category) ?? .all }
    public var query: FileQuery {
        var query = FileQuery()
        query.filter = .init(minimumBytes: record.minimumBytes, minimumDays: record.minimumDays, requireBoth: true)
        query.search = record.search
        return query
    }

    public func resume(using scanner: Scanner, now: Date = .now) throws -> (ExplorerFolderReview, ExplorerSelection.Review?, Bool) {
        guard try scanner.readExplorerDraft(now: now)?.stamp == stamp,
              scanner.permitsExplorerFolder(folder), let info = directoryInfo(folder),
              TrashRecovery.sameObject(record.root, info) else { throw SpaceInventory.Failure.changed }
        let same = scanner.explorerRules == record.rules && Stamp(info) == record.root
        // The draft holds no index. Rebuild every covered batch, never injecting saved totals or paths.
        let limit = record.batchSize ?? 50_000
        var review = try ExplorerFolderReview(folder, scanner: scanner, limit: limit)
        var restarted = !same
        if same, record.start.batches > 0 {
            do {
                for _ in 0..<record.start.batches { review = try review.advance(using: scanner) }
                guard review.start.positions.count == record.start.positions.count,
                      zip(review.start.positions, record.start.positions).allSatisfy({ a, b in
                          a.directory == b.directory && a.count == b.count && a.prefix == b.prefix
                      }) else { throw SpaceInventory.Failure.changed }
            } catch SpaceInventory.Failure.changed {
                review = try ExplorerFolderReview(folder, scanner: scanner, limit: limit)
                restarted = true
            }
        }
        let marks = try ExplorerSelection.Review(record.marks, scanner: scanner)
        guard let current = directoryInfo(folder), TrashRecovery.sameObject(record.root, current),
              try scanner.explorerDraftFile.read().stamp == stamp else {
            throw SpaceInventory.Failure.changed
        }
        return (review, count == 0 ? nil : marks, restarted)
    }
}

extension Scanner {
    fileprivate var explorerDraftFile: SupportFile { .init(home: home, filename: "ExplorerDraft.json") }

    fileprivate var explorerRules: Data { Data(SHA256.hash(data: Data(ignored.paths.joined(separator: "\0").utf8))) }

    fileprivate func readExplorerDraft(now: Date) throws -> ExplorerDraft? {
        let (stamp, data) = try explorerDraftFile.read()
        guard let stamp else { return nil }
        guard let data, let record = try? JSONDecoder().decode(ExplorerDraft.Record.self, from: data),
              record.valid(in: home) else { throw SupportFile.Failure.storage }
        guard (0..<604_800).contains(now.timeIntervalSince(record.date)) else {
            try explorerDraftFile.forget(stamp)
            return nil
        }
        return ExplorerDraft(record: record, stamp: stamp)
    }

    public func explorerDraft(now: Date = .now) async throws -> ExplorerDraft? {
        try readExplorerDraft(now: now)
    }

    public func forgetExplorerDraft(_ draft: ExplorerDraft) async throws {
        try explorerDraftFile.forget(draft.stamp)
    }

    public func forgetDamagedExplorerDraft() async throws {
        let (stamp, data) = try explorerDraftFile.read()
        guard let stamp else { return }
        if let data, let record = try? JSONDecoder().decode(ExplorerDraft.Record.self, from: data),
           record.valid(in: home) { throw SupportFile.Failure.stale }
        try explorerDraftFile.forget(stamp)
    }

    public func saveExplorerDraft(_ review: ExplorerFolderReview, marks: ExplorerSelection,
                                  query: FileQuery, category: Downloads.Category, order: ExplorerFolderReview.Order = .largest,
                                  page: Int = 0, anchor: URL? = nil, replacing draft: ExplorerDraft? = nil,
                                  now: Date = .now) async throws {
        guard let stamp = review.report.spaceRootStamp, review.report.home == home, review.ignored == ignored,
              permitsExplorerFolder(review.folder), directoryInfo(review.folder).map(Stamp.init) == stamp
        else { throw SpaceInventory.Failure.changed }
        let record = ExplorerDraft.Record(id: UUID(), date: now, folder: review.folder, root: stamp,
            rules: explorerRules, start: review.start, marks: Array(marks.checks.values), category: category.rawValue,
            minimumBytes: query.filter.minimumBytes, minimumDays: query.filter.minimumDays, search: query.search,
            order: order, page: page, anchor: anchor, batchSize: review.limit)
        guard record.valid(in: home) else { throw SpaceInventory.Failure.selection }
        _ = try explorerDraftFile.write(JSONEncoder().encode(record), replacing: draft?.stamp)
    }
}
