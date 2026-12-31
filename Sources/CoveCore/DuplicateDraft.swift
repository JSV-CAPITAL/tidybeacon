import Foundation

/// Review hints only. Each selected identity is bound to the keeper that was actually reviewed.
public struct DuplicateDraft: Codable, Sendable {
    public static let limit = 512
    struct Pair: Codable, Sendable {
        let url, keeper: URL
        let stamp, retained: Stamp
        let bytes: Int64
    }
    private let visual: Bool?
    let started: Date
    let query: DuplicateIndex.Query
    let page: Int
    private var pairs: [Pair]
    public var count: Int { pairs.count }
    public var picks: [URL: Int64] { Dictionary(pairs.map { ($0.url,$0.bytes) }, uniquingKeysWith: { a,_ in a }) }

    public init(report: Report, selected: Set<URL>, prior: Self? = nil) throws {
        guard let index = report.duplicateIndex, index.complete, selected.count <= Self.limit else {
            throw SpaceInventory.Failure.selection
        }
        visual = index.similar
        started = index.started
        page = index.page
        query = index.query
        let shown = Set(report.groups.flatMap(\.files).map(\.url))
        var previous = [URL: Pair]()
        pairs = []
        if let prior, prior.started == index.started, (prior.visual == true) == index.similar {
            if index.similar { previous = Dictionary(prior.pairs.map { ($0.url, $0) }, uniquingKeysWith: { a,_ in a }) }
            pairs = prior.pairs.filter { selected.contains($0.url) && !shown.contains($0.url) }
        }
        for group in report.groups {
            let marked = group.files.filter { selected.contains($0.url) }
            if marked.isEmpty { continue }
            guard !marked.contains(where: { report.imageConfidence[$0.url] == .possible }), group.copyProtection == nil, let keep = group.files.first(where: { !selected.contains($0.url) }),
                  group.splitKeeper == nil || group.splitKeeper == keep.url else { throw SpaceInventory.Failure.selection }
            for item in marked {
                if let pair = previous[item.url], !selected.contains(pair.keeper) {
                    guard pair.stamp == item.stamp, group.splitKeeper == nil || pair.keeper == group.splitKeeper,
                          group.files.contains(where: { $0.url == pair.keeper && $0.stamp == pair.retained })
                    else { throw SpaceInventory.Failure.changed }
                    pairs.append(pair)
                } else {
                    pairs.append(Pair(url: item.url, keeper: keep.url, stamp: item.stamp, retained: keep.stamp, bytes: item.allocated))
                }
            }
        }
        guard pairs.count == selected.count, Set(pairs.map(\.url)) == selected,
              selected.isDisjoint(with: pairs.map(\.keeper)) else { throw SpaceInventory.Failure.selection }
    }

    private func validated(_ root: URL, scanner: Scanner) throws -> [(Pair, Group)] {
        let selected = Set(pairs.map(\.url))
        guard count <= Self.limit, selected.count == count, selected.isDisjoint(with: pairs.map(\.keeper)),
              scanner.permitsExplorerFolder(root) else { throw SpaceInventory.Failure.selection }
        func item(_ url: URL, _ stamp: Stamp) -> FileItem? {
            guard url.isFileURL, url.pathComponents.starts(with: root.pathComponents),
                  !url.pathComponents.contains(".."), !url.path.contains("\0"),
                  scanner.permitsExplorerFolder(url.deletingLastPathComponent()),
                  let file = FileItem.capture(url), file.stamp == stamp, scanner.permitsExplorer(file) else { return nil }
            return file
        }
        return try pairs.compactMap { pair in
            try CarePacing.checkpoint()
            guard let file = item(pair.url, pair.stamp), file.allocated == pair.bytes,
                  let keep = item(pair.keeper, pair.retained), visual == true ? SimilarImages.matches(file, keep) : try Duplicates.identical(file, keep)
            else { return nil }
            return (pair, Group(kind: visual == true ? .similar : .copies, title: file.url.lastPathComponent, files: [keep,file]))
        }
    }

    func rechecked(_ root: URL, scanner: Scanner, similar: Bool = false) throws -> Self {
        guard (visual == true) == similar else { throw SpaceInventory.Failure.selection }
        var draft = self
        draft.pairs = try validated(root, scanner: scanner).map { $0.0 }
        return draft
    }

    // Preserve only strong, still grouped pairs. A newly split group must use its fixed anchor.
    func compatible(_ root: URL, scanner: Scanner, db: ReviewDatabase, deep: Bool) throws -> Self {
        var draft = try rechecked(root, scanner: scanner, similar: true)
        draft.pairs = try draft.pairs.filter { pair in
            try CarePacing.checkpoint()
            var ok = false
            try db.rows("""
                SELECT a.digest,EXISTS(SELECT 1 FROM entries WHERE seen=1 AND digest=a.digest LIMIT 1 OFFSET 128)
                FROM entries a JOIN entries b ON a.digest=b.digest
                WHERE a.path=? AND b.path=? AND a.seen=1 AND b.seen=1
                """, [.text(pair.url.path), .text(pair.keeper.path)]) { row in
                ok = (!deep && row.integer(1) == 0) || row.data(0) == Data(pair.keeper.path.utf8)
                return false
            }
            return ok
        }
        return draft
    }

    public func review(_ report: Report, scanner: Scanner) throws -> TrashPlan {
        guard let root = report.roots.first, report.scope == (visual == true ? .similar(root) : .duplicates(root)),
              report.home == scanner.home,
              report.duplicateIndex?.started == started, let stamp = report.folders.first?.stamp,
              directoryInfo(root).map(Stamp.init) == stamp else { throw SpaceInventory.Failure.changed }
        var all = report
        all.groups = try validated(root, scanner: scanner).map { $0.1 }
        try Task.checkCancellation()
        guard all.groups.count == count, let plan = TrashPlan(report: all, selection: Set(picks.keys))
        else { throw SpaceInventory.Failure.selection }
        return plan
    }
}
