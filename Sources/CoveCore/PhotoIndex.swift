import Foundation
import SQLite3
import CoreGraphics

public struct PhotoFilter: Equatable, Sendable, Codable {
    public enum Confidence: String, CaseIterable, Sendable, Codable {
        case all = "All matches"
        case exact = "Exact originals"
        case similar = "Similar only"
        case unchecked = "Unchecked originals"
    }
    public var dates: Range<Date>?
    public var minimumMiB = 0
    public var confidence = Confidence.all
    public var screenshots = false

    public init() {}
}

public struct PhotoCoverage: Sendable {
    public let groups, images, exactSets, exactImages, checked, protected, oversized, unavailable, pending: Int
    public var unchecked: Int { images - checked }
}

public struct PhotoPage: Sendable {
    public static let selectionLimit = 500
    static let size = 100
    public let groups: [[PhotoCandidate]]
    public let originals: PhotoOriginals
    public let matches: Set<String>
    public let potential: [PhotoCandidate.ID: Int64]
    public let filter: PhotoFilter
    public let number, count: Int
    public var last: Int { max(0, count - 1) / Self.size }
}

// The database and its undo journal belong only to this review. Empty filenames give
// SQLite a private temporary file that disappears on close. Never store original bytes.
private final class PhotoDatabase {
    enum Problem: LocalizedError {
        case storage
        var errorDescription: String? {
            "Couldn’t read or write the temporary Photos index. Check free space and rescan."
        }
    }
    private let db: OpaquePointer

    init() throws {
        var pointer: OpaquePointer?
        guard sqlite3_open("", &pointer) == SQLITE_OK, let pointer else {
            sqlite3_close(pointer)
            throw Problem.storage
        }
        db = pointer
        try run("""
            PRAGMA temp_store=FILE;
            PRAGMA cache_size=-2048;
            CREATE TABLE anchors (gid INTEGER PRIMARY KEY, n INTEGER, aspect REAL, hash INTEGER, pixels BLOB);
            CREATE TABLE bands (band INTEGER, gid INTEGER, PRIMARY KEY (band, gid)) WITHOUT ROWID;
            CREATE INDEX by_group ON bands(gid);
            CREATE TABLE photos (seq INTEGER PRIMARY KEY AUTOINCREMENT, id TEXT UNIQUE, key BLOB UNIQUE, gid INTEGER, info BLOB, screen INTEGER,
                                 created REAL, bytes INTEGER, state INTEGER, digest BLOB, exact INTEGER, attempt INTEGER);
            CREATE INDEX by_anchor ON photos(gid);
            CREATE INDEX originals ON photos(gid, digest);
            CREATE INDEX schedule ON photos(state, attempt);
            CREATE INDEX copies ON photos(exact);
            """)
        sqlite3_progress_handler(db, 1024, { _ in Task.isCancelled ? 1 : 0 }, nil)
    }

    deinit { sqlite3_close(db) }

    private func check(_ code: Int32) throws {
        if code == SQLITE_INTERRUPT { throw CancellationError() }
        guard code == SQLITE_OK else { throw Problem.storage }
    }

    func run(_ sql: String) throws { try check(sqlite3_exec(db, sql, nil, nil, nil)) }

    enum Value { case text(String), blob(Data) }
    struct Record {
        let pointer: OpaquePointer
        func integer(_ column: Int32) -> Int { Int(sqlite3_column_int64(pointer, column)) }
        func real(_ column: Int32) -> Double { sqlite3_column_double(pointer, column) }
        func data(_ column: Int32) -> Data? {
            guard let bytes = sqlite3_column_blob(pointer, column) else { return nil }
            return Data(bytes: bytes, count: Int(sqlite3_column_bytes(pointer, column)))
        }
    }

    func rows(_ sql: String, _ values: [Value] = [], visit: (Record) throws -> Bool = { _ in true }) throws {
        var statement: OpaquePointer?
        try check(sqlite3_prepare_v2(db, sql, -1, &statement, nil))
        guard let statement else { throw Problem.storage }
        defer { sqlite3_finalize(statement) }
        let copy = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        for (offset, value) in values.enumerated() {
            let i = Int32(offset + 1)
            switch value {
            case .text(let text):
                try check(sqlite3_bind_text(statement, i, text, -1, copy))
            case .blob(let data):
                try data.withUnsafeBytes {
                    try check(sqlite3_bind_blob(statement, i, $0.baseAddress, Int32($0.count), copy))
                }
            }
        }
        while true {
            let code = sqlite3_step(statement)
            if code == SQLITE_DONE { break }
            guard code == SQLITE_ROW else { try check(code); throw Problem.storage }
            if try !visit(Record(pointer: statement)) { break }
        }
    }
}

actor PhotoIndex {
    typealias Item = PhotoLibrary.Item
    typealias State = PhotoOriginals.State
    typealias Read = @Sendable (Item) async -> Data?
    typealias Recheck = @Sendable ([Item]) throws -> Set<String>
    typealias Source = @Sendable ((Item, CGImage) throws -> Void, @Sendable (String, Int) -> Void) throws -> (unsupported: Int, unavailable: Int)

    struct Result: Sendable {
        let id: UUID
        let page: PhotoPage
        let coverage: PhotoCoverage
        let selected: Set<String>
        let unsupported, unavailable, lowDetail, stale: Int
    }

    private struct Info: Codable {
        let item: Item
        let quality: PhotoQuality
        let batch: Int
    }

    private struct Row {
        let seq, group: Int
        var potential: Int64 = 0
        let state: State
        let digest: Data?
        let exact: Int?
        let candidate: PhotoCandidate
        let item: Item

        init(_ record: PhotoDatabase.Record) throws {
            guard let data = record.data(2), let state = State(rawValue: record.integer(4)) else {
                throw PhotoDatabase.Problem.storage
            }
            let info = try JSONDecoder().decode(Info.self, from: data)
            item = info.item
            seq = record.integer(0)
            group = record.integer(1)
            let bytes = record.integer(3)
            candidate = PhotoCandidate(asset: item, quality: info.quality, batchNumber: info.batch,
                                       measured: bytes > 0 ? Int64(bytes) : nil)
            self.state = state
            digest = record.data(5)
            let match = record.integer(6)
            exact = match > 0 ? match : nil
        }
    }

    private let db: PhotoDatabase
    private var revision: UUID?
    private var pending: UUID?
    private var busy = false
    private var attempt = 0
    private let columns = "seq, photos.gid, info, bytes, state, digest, exact"

    init() throws { db = try PhotoDatabase() }

    // A cancellation can race delivery to Workspace. Publish the transaction only
    // when the caller returns with its new revision, otherwise undo the whole pass.
    private func activate(_ id: UUID?) throws {
        try Task.checkCancellation()
        guard !busy else { throw PhotoLibrary.Problem.changed }
        if let pending {
            if id == pending {
                try db.run("COMMIT")
                revision = pending
            } else if id == revision {
                try db.run("ROLLBACK")
            } else { throw PhotoLibrary.Problem.changed }
            self.pending = nil
        }
        guard revision == id else { throw PhotoLibrary.Problem.changed }
    }

    func advance(after id: UUID?, batch: Int, source: Source?, filter: PhotoFilter = .init(), number: Int = 0,
                 selected: Set<String> = [], pass: PhotoOriginals.Pass = .init(), recheck: Recheck, read: Read,
                 progress: @Sendable (String, Int) -> Void = { _, _ in }) async throws -> Result {
        try activate(id)
        guard selected.count <= PhotoPage.selectionLimit else { throw PhotoLibrary.Problem.selection }
        busy = true
        defer { busy = false }
        try db.run("BEGIN")
        do {
            let stale = try revalidate(recheck, progress: progress)
            // Only carry marks for previously checked rows that survived revalidation.
            let valid = Set(try selectedRows(selected).map(\.item.id))
            var low = 0
            let stats = try source?({ item, image in
                try Task.checkCancellation()
                guard let fp = SimilarImages.Fingerprint(image, width: item.width, height: item.height) else {
                    low += 1
                    return
                }
                let quality = PhotoQuality(image, width: item.width, height: item.height, screenshot: item.isScreenshot)
                try append(Info(item: item, quality: quality, batch: batch), fp)
            }, progress)
            progress("Checking local originals", 0)
            attempt += 1
            try await compare(pass, retry: source == nil, read: read, progress: progress)
            let result = Result(id: UUID(), page: try page(filter, number, selected: valid), coverage: try coverage(),
                                selected: valid, unsupported: stats?.unsupported ?? 0, unavailable: stats?.unavailable ?? 0,
                                lowDetail: low, stale: stale)
            try Task.checkCancellation()
            pending = result.id
            return result
        } catch {
            try? db.run("ROLLBACK")
            throw error
        }
    }

    private func append(_ info: Info, _ image: SimilarImages.Fingerprint) throws {
        let item = info.item
        guard !item.id.isEmpty, !item.id.contains("\0") else { throw PhotoLibrary.Problem.changed }
        let keys = SimilarImages.Index<PhotoCandidate>.keys(image, screenshot: item.isScreenshot)
        var match: Int?
        // Stream crowded buckets too, without retaining thousands of candidate fingerprints.
        for key in keys {
            try db.rows("""
                SELECT gid, pixels, aspect, hash FROM bands JOIN anchors USING(gid)
                WHERE band = \(key) ORDER BY gid
                """) { record in
                try Task.checkCancellation()
                guard let pixels = record.data(1), let anchor = SimilarImages.Fingerprint(
                    pixels: pixels, aspect: record.real(2), hash: UInt64(bitPattern: Int64(record.integer(3))))
                else { throw PhotoDatabase.Problem.storage }
                if anchor.close(to: image, radius: 1) {
                    match = record.integer(0)
                    return false
                }
                return true
            }
            if match != nil { break }
        }
        let group: Int
        if let match {
            group = match
            try db.run("UPDATE anchors SET n = n + 1 WHERE gid = \(group)")
        } else {
            try db.rows("INSERT INTO anchors(n, aspect, hash, pixels) VALUES(1, \(image.aspect), \(Int64(bitPattern: image.hash)), ?)",
                        [.blob(Data(image.pixels))])
            var next = 0
            try db.rows("SELECT last_insert_rowid()") { next = $0.integer(0); return false }
            group = next
            try db.run("INSERT INTO bands VALUES " + keys.map { "(\($0), \(group))" }.joined(separator: ","))
        }
        let created = item.created.map { String($0.timeIntervalSince1970) } ?? "NULL"
        let bytes = item.bytes.map { String($0) } ?? "NULL"
        try db.rows("""
            INSERT INTO photos(id, key, gid, info, screen, created, bytes, state, attempt)
            VALUES(?, ?, \(group), ?, \(item.isScreenshot ? 1 : 0), \(created), \(bytes), \(State(item).rawValue), 0)
            """, [.text(item.id), .blob(PhotoDraft.key(item.id)), .blob(try JSONEncoder().encode(info))])
    }

    // Never reuse a changed anchor or split a previously verified keeper set.
    private func revalidate(_ changed: Recheck, progress: @Sendable (String, Int) -> Void) throws -> Int {
        var last = 0, scanned = 0, stale = 0
        while true {
            let chunk = try rows("WHERE seq > \(last) ORDER BY seq LIMIT 128")
            guard let end = chunk.last else { break }
            if scanned.isMultiple(of: 512) { progress("Rechecking earlier photos", scanned) }
            let invalid = try changed(chunk.map(\.item))
            let groups = Set(chunk.filter { invalid.contains($0.item.id) }.map(\.group))
            for group in groups {
                try db.rows("SELECT n FROM anchors WHERE gid = \(group)") { stale += $0.integer(0); return false }
                try db.run("""
                    DELETE FROM bands WHERE gid = \(group);
                    DELETE FROM photos WHERE gid = \(group);
                    DELETE FROM anchors WHERE gid = \(group);
                    """)
            }
            last = end.seq
            scanned += chunk.count
        }
        return stale
    }

    private func compare(_ budget: PhotoOriginals.Pass, retry: Bool, read: Read,
                         progress: @Sendable (String, Int) -> Void) async throws {
        var pass = budget
        let states: [State] = retry ? [.pending, .unavailable] : [.pending]
        for state in states {
            guard pass.canRead else { return }
            let candidates = try rows("""
                JOIN anchors USING(gid) WHERE state = \(state.rawValue) AND n > 1 AND attempt < \(attempt)
                ORDER BY attempt, seq LIMIT \(min(pass.reads, PhotoOriginals.maxReads))
                """)
            for row in candidates {
                guard pass.canRead else { return }
                let checked = budget.reads - pass.reads
                if checked.isMultiple(of: 8) { progress("Checking local originals", checked) }
                guard let data = try await pass.bytes(row.item, read: read) else {
                    try unavailable(row)
                    continue
                }
                let hash = PhotoOriginals.digest(data)
                var exact = "NULL"
                if let first = try rows("WHERE gid = \(row.group) AND digest = ? ORDER BY seq LIMIT 1", [.blob(hash)]).first {
                    guard pass.canRead else { return }
                    guard let original = try await pass.bytes(first.item, read: read) else {
                        try unavailable(row)
                        continue
                    }
                    guard first.item.id != row.item.id, first.item.isScreenshot == row.item.isScreenshot,
                          original == data else { throw PhotoLibrary.Problem.changed }
                    exact = String(first.exact ?? first.seq)
                    try db.run("UPDATE photos SET exact = \(exact) WHERE seq = \(first.seq)")
                }
                try db.rows("""
                    UPDATE photos SET digest = ?, state = \(State.checked.rawValue), exact = \(exact),
                                      bytes = \(data.count) WHERE seq = \(row.seq)
                    """, [.blob(hash)])
            }
        }
    }

    private func unavailable(_ row: Row) throws {
        try db.run("UPDATE photos SET state = \(State.unavailable.rawValue), attempt = \(attempt) WHERE seq = \(row.seq)")
    }

    private func rows(_ predicate: String, _ bindings: [PhotoDatabase.Value] = [], ranked: Bool = false) throws -> [Row] {
        var result = [Row]()
        let projection = ranked ? columns + ", potential" : columns
        try db.rows("SELECT \(projection) FROM photos " + predicate, bindings) {
            try Task.checkCancellation()
            var row = try Row($0)
            if ranked { row.potential = Int64($0.integer(7)) }
            result.append(row)
            return true
        }
        return result
    }

    private func coverage() throws -> PhotoCoverage {
        var result: PhotoCoverage?
        try db.rows("""
            SELECT (SELECT count(*) FROM anchors WHERE n > 1), count(*), count(DISTINCT exact), count(exact),
                sum(state = \(State.checked.rawValue)), sum(state = \(State.protected.rawValue)),
                sum(state = \(State.oversized.rawValue)), sum(state = \(State.unavailable.rawValue)),
                sum(state = \(State.pending.rawValue))
            FROM photos JOIN anchors USING(gid) WHERE n > 1
            """) { row in
            result = PhotoCoverage(groups: row.integer(0), images: row.integer(1), exactSets: row.integer(2),
                exactImages: row.integer(3), checked: row.integer(4), protected: row.integer(5),
                oversized: row.integer(6), unavailable: row.integer(7), pending: row.integer(8))
            return false
        }
        guard let result else { throw PhotoDatabase.Problem.storage }
        return result
    }

    func page(id: UUID, filter: PhotoFilter, number: Int, selected: Set<String>) throws -> PhotoPage {
        try activate(id)
        return try page(filter, number, selected: selected)
    }

    private func page(_ filter: PhotoFilter, _ number: Int, selected: Set<String>) throws -> PhotoPage {
        guard selected.count <= PhotoPage.selectionLimit, (0...1_000_000).contains(filter.minimumMiB)
        else { throw PhotoLibrary.Problem.selection }
        var clause = " WHERE n > 1"
        if filter.screenshots { clause += " AND screen = 1" }
        if filter.minimumMiB > 0 { clause += " AND bytes >= \(filter.minimumMiB * 1_048_576)" }
        if let dates = filter.dates {
            clause += " AND created >= \(dates.lowerBound.timeIntervalSince1970) AND created < \(dates.upperBound.timeIntervalSince1970)"
        }
        switch filter.confidence {
        case .all: break
        case .exact: clause += " AND exact IS NOT NULL"
        case .similar: clause += " AND digest IS NOT NULL AND exact IS NULL"
        case .unchecked: clause += " AND digest IS NULL"
        }
        var count = 0
        let joined = "JOIN anchors USING(gid)"
        try db.rows("SELECT count(*) FROM photos " + joined + clause) { count = $0.integer(0); return false }
        let size = PhotoPage.size
        let page = min(max(0, number), max(0, count - 1) / size)
        // Rank entire groups before slicing a page. Reserve one original per exact set,
        // or the largest checked image if the group has similar previews only.
        let ranking = """
            LEFT JOIN (
                SELECT gid, SUM(total) - CASE WHEN count(exact) = 0 THEN MAX(largest)
                    ELSE SUM(CASE WHEN exact IS NOT NULL THEN largest ELSE 0 END) END AS potential
                FROM (SELECT gid, exact, sum(bytes) AS total, max(bytes) AS largest
                      FROM photos WHERE digest IS NOT NULL GROUP BY gid, exact)
                GROUP BY gid
            ) USING(gid)
            """
        let matches = try rows("""
            \(joined) \(ranking) \(clause)
            ORDER BY coalesce(potential, 0) DESC, photos.gid, seq LIMIT \(size) OFFSET \(page * size)
            """, ranked: true)
        return try context(matches, selected: selected, filter: filter, number: page, count: count)
    }

    private func selectedRows(_ selected: Set<String>) throws -> [Row] {
        guard !selected.isEmpty else { return [] }
        guard selected.count <= PhotoPage.selectionLimit else { throw PhotoLibrary.Problem.selection }
        let params = Array(repeating: "?", count: selected.count).joined(separator: ",")
        return try rows("WHERE id IN (\(params)) AND digest IS NOT NULL ORDER BY gid, seq", selected.map { .text($0) })
    }

    func review(id: UUID, selected: Set<String>, recheck: Recheck) throws -> PhotoPage {
        try activate(id)
        let selections = try selectedRows(selected)
        guard selections.count == selected.count else { throw PhotoLibrary.Problem.changed }
        let review = try context(selections, selected: selected, filter: .init(), number: 0,
                                 count: selections.count, requireCheckedKeeper: true)
        let groups = try PhotoLibrary.review(groups: review.groups.map { $0.compactMap(\.asset) }, selected: selected)
        guard try recheck(groups.flatMap { $0 }).isEmpty else { throw PhotoLibrary.Problem.changed }
        return review
    }

    func marks(id: UUID, selected: Set<String>, recheck: Recheck) throws -> [PhotoDraft.Mark] {
        try activate(id)
        guard !selected.isEmpty else { return [] }
        let page = try review(id: id, selected: selected, recheck: recheck)
        let originals = page.originals
        var marks = [PhotoDraft.Mark]()
        for group in page.groups {
            let items = group.compactMap(\.asset)
            for item in items where selected.contains(item.id) {
                let set = originals.number(item.id)
                guard let keeper = items.first(where: {
                    !selected.contains($0.id) && (set == nil || set == originals.number($0.id))
                }) else { throw PhotoLibrary.Problem.selection }
                marks.append(try PhotoDraft.Mark(target: originals.reference(item),
                                                  keeper: originals.reference(keeper), exact: set != nil))
            }
        }
        return marks
    }

    func restored(id: UUID, marks: [PhotoDraft.Mark], recheck: Recheck) throws -> Set<String> {
        try activate(id)
        guard marks.count <= PhotoPage.selectionLimit else { throw PhotoLibrary.Problem.selection }
        var selected = Set<String>()
        for mark in marks {
            guard let target = try rows("WHERE key = ?", [.blob(mark.target.key)]).first,
                  let keeper = try rows("WHERE key = ?", [.blob(mark.keeper.key)]).first,
                  target.group == keeper.group, target.state == .checked, keeper.state == .checked,
                  target.item.id != keeper.item.id, (target.exact != nil) == mark.exact,
                  !mark.exact || keeper.exact == target.exact,
                  try PhotoDraft.Reference(target.item, digest: target.digest) == mark.target,
                  try PhotoDraft.Reference(keeper.item, digest: keeper.digest) == mark.keeper,
                  try recheck([target.item, keeper.item]).isEmpty else { continue }
            selected.insert(target.item.id)
        }
        if !selected.isEmpty { _ = try review(id: id, selected: selected, recheck: recheck) }
        return selected
    }

    /// Rebuild the preview anchor and original sets from survivors before another batch.
    func continuing(id: UUID, removed: Set<String>, filter: PhotoFilter, number: Int, recheck: Recheck,
                    preview: @Sendable (Item) -> CGImage?) throws -> Result {
        try activate(id)
        let targets = try selectedRows(removed)
        guard !removed.isEmpty, targets.count == removed.count else { throw PhotoLibrary.Problem.changed }
        try db.run("BEGIN")
        do {
            for (gid, rowsToRemove) in Dictionary(grouping: targets, by: \.group) {
                let first = try rows("WHERE gid = \(gid) ORDER BY seq LIMIT 1").first
                guard let first else { throw PhotoLibrary.Problem.changed }
                for row in rowsToRemove {
                    try db.run("DELETE FROM photos WHERE seq = \(row.seq)")
                }
                for set in Set(rowsToRemove.compactMap(\.exact)) {
                    try db.run("""
                        UPDATE photos SET exact = NULL WHERE exact = \(set)
                        AND (SELECT count(*) FROM photos WHERE exact = \(set)) = 1
                        """)
                }
                try db.run("UPDATE anchors SET n = n - \(rowsToRemove.count) WHERE gid = \(gid)")
                guard removed.contains(first.item.id) else { continue }
                guard let keeper = try rows("WHERE gid = \(gid) ORDER BY seq LIMIT 1").first?.item,
                      let image = preview(keeper),
                      let fp = SimilarImages.Fingerprint(image, width: keeper.width, height: keeper.height)
                else { throw PhotoLibrary.Problem.changed }
                let keys = SimilarImages.Index<PhotoCandidate>.keys(fp, screenshot: keeper.isScreenshot)
                try db.run("DELETE FROM bands WHERE gid = \(gid)")
                try db.run("INSERT INTO bands VALUES " + keys.map { "(\($0), \(gid))" }.joined(separator: ","))
                try db.rows("""
                    UPDATE anchors SET aspect = \(fp.aspect), hash = \(Int64(bitPattern: fp.hash)), pixels = ? WHERE gid = \(gid)
                    """, [.blob(Data(fp.pixels))])
            }
            let stale = try revalidate(recheck, progress: { _, _ in })
            let result = Result(id: UUID(), page: try page(filter, number, selected: []), coverage: try coverage(),
                                selected: [], unsupported: 0, unavailable: 0, lowDetail: 0, stale: stale)
            try db.run("COMMIT")
            revision = result.id
            return result
        } catch {
            try? db.run("ROLLBACK")
            throw error
        }
    }

    // A filter or page boundary may hide all the keepers. Bring back one copy for
    // each affected exact set and one preview companion for any remaining singleton.
    private func context(_ seeds: [Row], selected: Set<String>, filter: PhotoFilter, number: Int,
                         count: Int, requireCheckedKeeper: Bool = false) throws -> PhotoPage {
        var groups = [[PhotoCandidate]]()
        var originals = PhotoOriginals()
        let matches = Set(seeds.map(\.item.id))
        var potential = [PhotoCandidate.ID: Int64]()
        var previous: Int?
        let grouped = Dictionary(grouping: seeds, by: \.group)
        for first in seeds where first.group != previous {
            let group = first.group
            previous = group
            var display = grouped[group] ?? []
            func companion(_ subset: [Row], exact: Int?) throws {
                guard subset.count == 1 || subset.allSatisfy({ selected.contains($0.item.id) }) else { return }
                var fallback: Row?
                let clause = exact.map { "exact = \($0)" } ?? "gid = \(group)"
                try db.rows("SELECT \(columns) FROM photos WHERE \(clause) ORDER BY seq") { record in
                    try Task.checkCancellation()
                    let row = try Row(record)
                    if matches.contains(row.item.id) || (requireCheckedKeeper && row.state != .checked) { return true }
                    fallback = row
                    return selected.contains(row.item.id)
                }
                guard let fallback, !selected.contains(fallback.item.id) || subset.contains(where: { !selected.contains($0.item.id) })
                else { throw PhotoLibrary.Problem.selection }
                display.append(fallback)
            }
            for (key, copies) in Dictionary(grouping: display, by: \.exact) where key != nil {
                try companion(copies, exact: key)
            }
            try companion(display, exact: nil)
            display.sort { $0.seq < $1.seq }
            for row in display {
                try originals.add(row.item.id, state: row.state, digest: row.digest, exact: row.exact)
            }
            if let id = display.first?.candidate.id { potential[id] = first.potential }
            groups.append(display.map(\.candidate))
        }
        return PhotoPage(groups: groups, originals: originals, matches: matches, potential: potential, filter: filter, number: number, count: count)
    }
}
