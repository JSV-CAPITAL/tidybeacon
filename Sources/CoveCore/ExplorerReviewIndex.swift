import Foundation
import SQLite3

extension ExplorerFolderReview {
    public enum Order: String, CaseIterable, Sendable, Codable {
        case largest = "Largest first"
        case name = "Filename"
        case oldest = "Oldest first"
        case newest = "Newest first"
        case path = "Path"

        fileprivate var columns: String {
            switch self {
            case .largest: "bytes DESC, path"
            case .name: "name, path"
            case .oldest: "modified, path"
            case .newest: "modified DESC, path"
            case .path: "path"
            }
        }
    }

    public struct Page: Sendable {
        public struct Row: Identifiable, Sendable {
            public var id: URL { reference.url }
            public let file: FileItem?
            fileprivate let reference: TrashRetry.Reference

            @discardableResult
            public func mark(in marks: inout ExplorerSelection) -> Bool {
                guard let file, marks.count < BulkCleanup.explorerCapacity else { return false }
                return marks.insert(file, check: reference)
            }

            public func preview(using scanner: Scanner) -> URL? {
                guard file != nil else { return nil }
                return reference.refresh(.explorer, scanner: scanner, smart: false, folders: [],
                                         requireSameFile: true, now: .now)?.url
            }
        }

        public let rows: [Row]
        public let count: Int
        public let total: Int64
        public let number: Int
        public var last: Int { max(0, count - 1) / BulkCleanup.batchLimit }
    }

    public enum MarkAction: String, CaseIterable, Sendable {
        case select = "Select All Matching"
        case deselect = "Deselect All Matching"
        case invert = "Invert Matching"
    }

    public struct Proposal: Sendable {
        public let selection: ExplorerSelection
        public let added, removed, outsideFilter, unavailable, deferred: Int
    }

    /// Stream the frozen index in sort order. Keep earlier Explorer picks immutable.
    public func propose(_ action: MarkAction, query: FileQuery, category: Downloads.Category, order: Order,
                        chosen: ExplorerSelection, prior: ExplorerSelection, capacity: Int,
                        using scanner: Scanner) async throws -> Proposal {
        let limit = max(0, min(capacity, BulkCleanup.explorerCapacity) - prior.count)
        var kept = chosen
        var additions = [Page.Row]()
        var outside = chosen.urls
        var unavailable = 0, deferred = 0, number = 0
        repeat {
            let matches = try await page(query: query, category: category, order: order, number: number, using: scanner)
            guard matches.number == number else { throw SpaceInventory.Failure.changed }
            for row in matches.rows where !prior.contains(row.id) {
                if outside.remove(row.id) != nil {
                    if action != .select { kept.remove(row.id) }
                    if row.file == nil { unavailable += 1 }
                } else if action != .deselect {
                    if row.file == nil { unavailable += 1 }
                    else if additions.count >= limit { deferred += 1 }
                    else { additions.append(row) }
                }
            }
            if number == matches.last { break }
            number += 1
        } while true
        // Inversion can free slots late in the scan. Count those before applying the cap.
        var result = kept
        for row in additions {
            try Task.checkCancellation()
            if result.count >= limit { deferred += 1; continue }
            guard row.mark(in: &result) else {
                throw SpaceInventory.Failure.selection
            }
        }
        return Proposal(selection: result, added: result.count - kept.count, removed: chosen.count - kept.count,
                        outsideFilter: outside.count, unavailable: unavailable, deferred: deferred)
    }

    public func page(query: FileQuery, category: Downloads.Category, order: Order, number: Int,
                     anchor: URL? = nil, using scanner: Scanner) async throws -> Page {
        guard scanner.home == report.home, scanner.ignored == ignored,
              let original = report.spaceRootStamp, let current = directoryInfo(folder),
              TrashRecovery.sameObject(original, current), scanner.permitsExplorerFolder(folder)
        else { throw SpaceInventory.Failure.changed }
        let result = try index.lookup(id: id, batch: batch, date: report.date, query: query, category: category,
                                      order: order, number: number, anchor: anchor)
        // A stale match remains visible, but never becomes a mark for a replacement at the same path.
        let rows = try result.refs.map { ref -> Page.Row in
            try Task.checkCancellation()
            guard ref.root == folder, ref.directory == original else { throw SpaceInventory.Failure.changed }
            let file = ref.refresh(.explorer, scanner: scanner, smart: false, folders: [], requireSameFile: true, now: .now)
            return Page.Row(file: file, reference: ref)
        }
        return Page(rows: rows, count: result.count, total: result.total, number: result.number)
    }
}

/// One unnamed SQLite database per open sheet. SQLite spills to private temporary storage
/// and removes it on close. The lock serializes the connection and the current sort order.
final class ExplorerReviewIndex: @unchecked Sendable {
    private let db: OpaquePointer
    private let lock = NSLock()
    private struct Filter: Equatable {
        let id: UUID
        let query: FileQuery
        let category: Downloads.Category
        let order: ExplorerFolderReview.Order
    }
    private var cache: (filter: Filter, count: Int, total: Int64)?

    private enum Failure: LocalizedError {
        case storage
        var errorDescription: String? {
            "Couldn’t prepare the temporary folder index. Check available space or review a smaller folder."
        }
    }

    init() throws {
        var connection: OpaquePointer?
        guard sqlite3_open("", &connection) == SQLITE_OK, let connection else {
            sqlite3_close(connection)
            throw Failure.storage
        }
        db = connection
        try execute("""
            PRAGMA temp_store=FILE;
            PRAGMA cache_size=-2048;
            CREATE TABLE batches (number INTEGER PRIMARY KEY, id TEXT NOT NULL);
            CREATE TABLE files (batch INTEGER, path TEXT UNIQUE, name TEXT, search TEXT, kind TEXT,
                                bytes INTEGER, modified REAL, reference BLOB);
            CREATE INDEX files_batch ON files(batch);
            CREATE TABLE matches (position INTEGER PRIMARY KEY, entry INTEGER);
            """)
        sqlite3_progress_handler(db, 1024, { _ in Task.isCancelled ? 1 : 0 }, nil)
    }

    deinit { sqlite3_close(db) }

    private func check(_ code: Int32, expecting: Int32 = SQLITE_OK) throws {
        guard code == expecting else {
            if code == SQLITE_INTERRUPT { throw CancellationError() }
            if code == SQLITE_CONSTRAINT { throw SpaceInventory.Failure.changed }
            throw Failure.storage
        }
    }

    private func execute(_ sql: String) throws {
        try check(sqlite3_exec(db, sql, nil, nil, nil))
    }

    private func statement<T>(_ sql: String, _ body: (OpaquePointer) throws -> T) throws -> T {
        var value: OpaquePointer?
        try check(sqlite3_prepare_v2(db, sql, -1, &value, nil))
        guard let value else { throw Failure.storage }
        defer { sqlite3_finalize(value) }
        return try body(value)
    }

    private func bind(_ text: String, to stmt: OpaquePointer, at position: Int32) throws {
        try check(sqlite3_bind_text(stmt, position, text, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self)))
    }

    private func verify(_ id: UUID, batch: Int) throws {
        try statement("SELECT id FROM batches WHERE number = \(batch)") { stmt in
            guard sqlite3_step(stmt) == SQLITE_ROW, let raw = sqlite3_column_text(stmt, 0),
                  String(cString: raw) == id.uuidString else { throw SpaceInventory.Failure.changed }
        }
    }

    func append(_ report: Report, checks: [URL: TrashRetry.Reference], batch: Int, id: UUID, after previous: UUID?) throws {
        try lock.withLock {
            try Task.checkCancellation()
            if let previous { try verify(previous, batch: batch - 1) }
            // A cancelled continuation may have committed just before publication. Replace only its suffix.
            cache = nil
            try execute("BEGIN")
            do {
                try execute("""
                    DELETE FROM files WHERE batch >= \(batch);
                    DELETE FROM batches WHERE number >= \(batch);
                    INSERT INTO batches VALUES(\(batch), '\(id.uuidString)');
                    """)
                let encoder = JSONEncoder()
                try statement("INSERT INTO files VALUES(\(batch), ?, ?, ?, ?, ?, ?, ?)") { stmt in
                    for file in report.files {
                        try Task.checkCancellation()
                        try autoreleasepool {
                            guard let ref = checks[file.url] else { throw SpaceInventory.Failure.changed }
                            try bind(file.url.path, to: stmt, at: 1)
                            try bind(file.url.lastPathComponent.lowercased(), to: stmt, at: 2)
                            try bind(file.url.path.folding(options: .caseInsensitive, locale: .current), to: stmt, at: 3)
                            try bind(Downloads.category(of: file).rawValue, to: stmt, at: 4)
                            try check(sqlite3_bind_int64(stmt, 5, file.allocated))
                            try check(sqlite3_bind_double(stmt, 6, file.modified.timeIntervalSince1970))
                            try encoder.encode(ref).withUnsafeBytes { bytes in
                                try check(sqlite3_bind_blob(stmt, 7, bytes.baseAddress, Int32(bytes.count),
                                                            unsafeBitCast(-1, to: sqlite3_destructor_type.self)))
                            }
                            try check(sqlite3_step(stmt), expecting: SQLITE_DONE)
                            try check(sqlite3_reset(stmt))
                        }
                    }
                }
                try Task.checkCancellation()
                try execute("COMMIT")
            } catch {
                try? execute("ROLLBACK")
                throw error
            }
        }
    }

    // Materialize only row IDs in the requested order. Page changes then use the position key.
    private func filter(_ filter: Filter, batch: Int, date: Date) throws -> (Int, Int64) {
        if let cache, cache.filter == filter { return (cache.count, cache.total) }
        cache = nil
        let options = filter.query.filter
        let conjunction = options.requireBoth || options.minimumBytes == 0 || options.minimumDays == 0 ? "AND" : "OR"
        let text = filter.query.search.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.contains("\0") else { throw SpaceInventory.Failure.selection }
        try execute("DELETE FROM matches")
        try statement("""
            INSERT INTO matches(entry) SELECT rowid FROM files
            WHERE batch <= \(batch) AND (bytes >= ? \(conjunction) (? IS NULL OR modified <= ?))
                AND (? IS NULL OR kind = ?) AND instr(search, ?) > 0
            ORDER BY \(filter.order.columns)
            """) { stmt in
            try check(sqlite3_bind_int64(stmt, 1, options.minimumBytes))
            if options.minimumDays > 0 {
                let cutoff = date.timeIntervalSince1970 - Double(options.minimumDays) * 86_400
                for i: Int32 in [2, 3] { try check(sqlite3_bind_double(stmt, i, cutoff)) }
            }
            if filter.category != .all {
                for i: Int32 in [4, 5] { try bind(filter.category.rawValue, to: stmt, at: i) }
            }
            try bind(text.folding(options: .caseInsensitive, locale: .current), to: stmt, at: 6)
            try check(sqlite3_step(stmt), expecting: SQLITE_DONE)
        }
        let totals = try statement("SELECT COUNT(*), SUM(bytes) FROM matches JOIN files ON entry = files.rowid") { stmt in
            try check(sqlite3_step(stmt), expecting: SQLITE_ROW)
            return (Int(sqlite3_column_int64(stmt, 0)), sqlite3_column_int64(stmt, 1))
        }
        cache = (filter, totals.0, totals.1)
        return totals
    }

    func lookup(id: UUID, batch: Int, date: Date, query: FileQuery, category: Downloads.Category,
                order: ExplorerFolderReview.Order, number: Int, anchor: URL?) throws
        -> (refs: [TrashRetry.Reference], count: Int, total: Int64, number: Int) {
        try lock.withLock {
            try Task.checkCancellation()
            try verify(id, batch: batch)
            let key = Filter(id: id, query: query, category: category, order: order)
            let (count, total) = try filter(key, batch: batch, date: date)
            let size = BulkCleanup.batchLimit
            var page = min(max(0, number), max(0, count - 1) / size)
            if let anchor {
                try statement("SELECT position FROM matches JOIN files ON entry = files.rowid WHERE path = ?") { stmt in
                    try bind(anchor.path, to: stmt, at: 1)
                    let code = sqlite3_step(stmt)
                    if code == SQLITE_ROW { page = (Int(sqlite3_column_int64(stmt, 0)) - 1) / size }
                    else { try check(code, expecting: SQLITE_DONE) }
                }
            }
            let decoder = JSONDecoder()
            let refs = try statement("""
                SELECT reference FROM matches JOIN files ON entry = files.rowid
                WHERE position > \(page * size) ORDER BY position LIMIT \(size)
                """) { stmt in
                var refs = [TrashRetry.Reference]()
                while true {
                    let code = sqlite3_step(stmt)
                    if code == SQLITE_DONE { break }
                    try check(code, expecting: SQLITE_ROW)
                    guard let bytes = sqlite3_column_blob(stmt, 0) else { throw Failure.storage }
                    let data = Data(bytes: bytes, count: Int(sqlite3_column_bytes(stmt, 0)))
                    refs.append(try decoder.decode(TrashRetry.Reference.self, from: data))
                }
                return refs
            }
            return (refs, count, total, page)
        }
    }
}
