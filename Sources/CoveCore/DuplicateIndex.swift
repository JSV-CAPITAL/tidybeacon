import Foundation

/// A checkpoint can nominate candidates. Only freshly compared files enter the normal Trash review.
public struct DuplicateIndex: Sendable {
    public enum Action: Sendable { case resume, refresh, deepen, page(Int), forget, save(DuplicateDraft), restore, discard }
    public struct Query: Codable, Equatable, Sendable {
        public enum Filter: String, CaseIterable, Codable, Sendable {
            case all = "All groups", large = "100 MB or larger", split = "Over 128 items", screenshots = "Screenshots", photos = "Other images", megabyte = "Contains image ≥ 1 MiB"
        }
        public enum Order: String, CaseIterable, Codable, Sendable {
            case savings = "Estimated savings", copies = "Most images", path = "First path"
        }
        public var order: Order?
        public var text = ""
        public var filter = Filter.all
        public init() {}
    }
    public let similar: Bool
    public let deepComparisons: Int?
    public let limited: Int
    public let query: Query
    public let reusedComparisons: Int
    public let hasDraft: Bool
    public let savedCount: Int
    public let restored: DuplicateDraft?
    public let sections: Int
    public let checked: Int
    public let inventoryDone: Bool
    public let remaining, reused, indexed, candidates, oversized, page, pages: Int
    public let started: Date
    public var complete: Bool { inventoryDone && remaining == 0 }
    struct Session: Codable {
        let root: URL
        let directory: Stamp
        let rules: [String]
        let started: Date
        var checkingDraft: Bool?
        var draft: DuplicateDraft?
        var deep: SimilarImages.DeepCursor?
        var cursor = ExplorerFolderReview.Checkpoint()
    }
}

extension Scanner {
    public func scanDuplicates(_ folder: URL?, action: DuplicateIndex.Action, query: DuplicateIndex.Query = .init(),
                               similar: Bool = false, limit: Int = 2000, progress: @Sendable (String,Int) -> Void) throws -> Report? {
        var next = action
        while true {
            try Task.checkCancellation()
            let report = try autoreleasepool {
                try duplicatePass(folder, action: next, query: query, similar: similar, limit: limit)
            }
            guard let index = report?.duplicateIndex else { return report }
            let total = index.checked + index.remaining
            let coverage = total > 0 ? " · \(Int(100 * Double(index.checked) / Double(total)))% of eligible images" : ""
            if let count = index.deepComparisons {
                progress("Deep review · \(count) comparisons · \(index.remaining) images pending\(coverage)", index.checked)
            } else if index.similar && index.inventoryDone {
                progress("Compared \(index.checked) images · \(index.remaining) pending · \(index.reused) reused\(coverage)", index.checked)
            } else if index.inventoryDone {
                progress("Fingerprinted \(index.checked) · \(index.remaining) pending · \(index.reused) reused", index.indexed)
            } else {
                progress("Discovering files · \(index.indexed) eligible", report?.examined ?? 0)
            }
            if index.complete || action.isPaging { return report }
            next = .resume
        }
    }

    public func duplicatePass(_ root: URL?, action: DuplicateIndex.Action, query input: DuplicateIndex.Query = .init(), similar: Bool = false, limit: Int = 2000, now: Date = .now,
                              progress: @Sendable (String, Int) -> Void = { _,_ in }) throws -> Report? {
        let db = try SupportFile(home: home, filename: similar ? "SimilarImages.sqlite" : "Duplicates.sqlite").reviewDatabase()
        try db.run("""
            PRAGMA max_page_count=131072;
            PRAGMA secure_delete=ON;
            CREATE TABLE IF NOT EXISTS checkpoint(value BLOB);
            CREATE TABLE IF NOT EXISTS entries(path TEXT PRIMARY KEY, stamp BLOB, size INTEGER, bytes INTEGER,
                digest BLOB, seen INTEGER, failed INTEGER, reused INTEGER);
            CREATE INDEX IF NOT EXISTS sizes ON entries(seen,size,path);
            CREATE INDEX IF NOT EXISTS hashes ON entries(seen,digest);
            BEGIN IMMEDIATE;
            """)
        defer { try? db.run("ROLLBACK") }
        if similar {
            try db.run("""
                CREATE TABLE IF NOT EXISTS aspectBands(screen INTEGER,band INTEGER,path TEXT,PRIMARY KEY(screen,band,path)) WITHOUT ROWID;
                CREATE TABLE IF NOT EXISTS deepanchors(path TEXT PRIMARY KEY, screen INTEGER);
                CREATE TABLE IF NOT EXISTS visual(path TEXT PRIMARY KEY,sample BLOB,screen INTEGER,limited INTEGER);
                CREATE TABLE IF NOT EXISTS anchors(band INTEGER,path TEXT,id BLOB,PRIMARY KEY(band,path));
                """)
        }
        let clear = "DELETE FROM checkpoint; DELETE FROM entries;" + (similar ? "DELETE FROM visual; DELETE FROM anchors; DELETE FROM aspectBands; DELETE FROM deepanchors;" : "")
        if case .forget = action { try db.run(clear + " COMMIT"); return nil }
        let decoder = JSONDecoder(), encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        var saved: DuplicateIndex.Session?
        try db.rows("SELECT value FROM checkpoint LIMIT 1") {
            saved = try decoder.decode(DuplicateIndex.Session.self, from: $0.data(0) ?? Data())
            return false
        }
        if let prior = saved, prior.started > now || now.timeIntervalSince(prior.started) >= 604800 || prior.rules != ignored.paths {
            try db.run(clear + " COMMIT")
            return nil
        }
        guard let root, permitsExplorerFolder(root), allowed(root), let directory = directoryInfo(root) else {
            throw ScanError.unsupportedFolder
        }
        if let cursor = saved?.cursor {
            guard cursor.batches > 0, cursor.batches < Int.max, cursor.examined >= 0, cursor.examined < Int.max-2000,
                  cursor.eligible >= 0, cursor.eligible <= cursor.examined, cursor.bytes >= 0,
                  cursor.ignored >= 0, cursor.ignored < Int.max-2000, cursor.excluded >= 0, cursor.excluded <= cursor.examined,
                  cursor.denied >= 0, cursor.denied <= cursor.examined, cursor.skipped >= 0, cursor.skipped <= cursor.examined
            else { throw ReviewDatabase.Problem.storage }
        }
        let restart: Bool
        if case .refresh = action { restart = true } else { restart = false }
        if let prior = saved, prior.root != root || !TrashRecovery.sameObject(prior.directory, directory) {
            guard restart else { throw SpaceInventory.Failure.changed }
            try db.run(clear)
            saved = nil
        }
        let carry = similar && restart && saved?.draft?.started == saved?.started ? saved?.draft : nil
        if restart {
            if similar { try db.run("DELETE FROM anchors; DELETE FROM aspectBands; DELETE FROM deepanchors") }
            try db.run("DELETE FROM entries WHERE seen=0; UPDATE entries SET seen=0,failed=0,reused=0")
            saved = nil
        }
        var session = saved ?? DuplicateIndex.Session(root: root, directory: Stamp(directory), rules: ignored.paths, started: now)
        if let carry {
            session = DuplicateIndex.Session(root: root, directory: Stamp(directory), rules: ignored.paths,
                                             started: carry.started, checkingDraft: true, draft: carry)
        }
        guard session.directory == Stamp(directory) else { throw SpaceInventory.Failure.changed }
        let budget = min(2000, max(1,limit))
        var query = input
        var restored: DuplicateDraft?
        var requested = 0
        if action.isPaging {
            guard saved != nil, session.cursor.positions.isEmpty else { throw SpaceInventory.Failure.changed }
            switch action {
            case .page(let n): requested = n
            case .save(let draft):
                guard draft.started == session.started, draft.count <= DuplicateDraft.limit else { throw SpaceInventory.Failure.selection }
                session.draft = draft
                requested = draft.page
            case .discard: session.draft = nil
            case .restore:
                guard let draft = session.draft, draft.started == session.started else { throw SpaceInventory.Failure.selection }
                restored = try draft.rechecked(root, scanner: self, similar: similar)
                query = draft.query
                requested = draft.page
            default: break
            }
            if action.changesDraft {
                let data = try encoder.encode(session)
                guard data.count < 1_000_000 else { throw SupportFile.Failure.tooLarge }
                try db.rows("UPDATE checkpoint SET value=?", [.blob(data)])
            }
        } else {
            requested = 0
            if session.cursor.batches == 0 || !session.cursor.positions.isEmpty {
                progress("Indexing local files", session.cursor.examined)
                let (cursor, batch, _, _) = try ExplorerFolderReview.discover(root, scanner: self, limit: budget,
                                                                             start: session.cursor, duplicates: true)
                for file in batch.files where !similar || SimilarImages.supports(file.url) {
                    try CarePacing.checkpoint()
                    try db.rows("""
                        INSERT INTO entries VALUES(?,?,\(file.size),\(file.allocated),NULL,1,0,0)
                        ON CONFLICT(path) DO UPDATE SET seen=1,size=excluded.size,bytes=excluded.bytes,
                          reused=(stamp=excluded.stamp AND digest IS NOT NULL),
                          digest=CASE WHEN stamp=excluded.stamp THEN digest END,stamp=excluded.stamp
                        """, [.text(file.url.path),.blob(try encoder.encode(file.stamp))])
                }
                session.cursor = cursor
                if cursor.positions.isEmpty { try db.run("DELETE FROM entries WHERE seen=0") }
                if similar && cursor.positions.isEmpty {
                    try db.run("DELETE FROM visual WHERE path NOT IN (SELECT path FROM entries WHERE reused=1); UPDATE entries SET digest=NULL")
                }
                try db.run("DELETE FROM checkpoint")
                try db.rows("INSERT INTO checkpoint VALUES(?)", [.blob(try encoder.encode(session))])
            }
        }
        let cursor = session.cursor
        let done = cursor.batches > 0 && cursor.positions.isEmpty
        func count(_ sql: String) throws -> Int {
            var value = 0
            try db.rows(sql) { value = $0.integer(0); return false }
            return value
        }
        func current(_ row: ReviewDatabase.Record) throws -> FileItem? {
            let url = URL(filePath: row.text(0), directoryHint: .notDirectory)
            guard url.pathComponents.starts(with: root.pathComponents), !url.pathComponents.contains(".."),
                  !url.path.contains("\0"), permitsExplorerFolder(url.deletingLastPathComponent()), let file = FileItem.capture(url), file.size == row.integer(2),
                  file.stamp == (try decoder.decode(Stamp.self, from: row.data(1) ?? Data())),
                  permitsExplorer(file), permitsMove(from: url.deletingLastPathComponent(), scope: similar ? .similar(root) : .duplicates(root))
            else { return nil }
            return file
        }
        let pending = similar ? "FROM entries WHERE seen=1 AND failed=0 AND digest IS NULL" : """
            FROM entries WHERE seen=1 AND failed=0 AND digest IS NULL AND EXISTS
            (SELECT 1 FROM entries b WHERE b.seen=1 AND b.size=entries.size AND b.path!=entries.path)
            """
        if case .deepen = action {
            guard similar, done, saved != nil, session.deep == nil, try count("SELECT count(*) \(pending)") == 0 else {
                throw SpaceInventory.Failure.changed
            }
            session.checkingDraft = session.draft != nil
            session.deep = .init(indexed: true)
            try db.run("DELETE FROM aspectBands; DELETE FROM deepanchors; UPDATE entries SET digest=NULL")
        }
        if done && !action.isPaging, var deep = session.deep {
            guard similar else { throw ReviewDatabase.Problem.storage }
            try SimilarImages.deepen(db, cursor: &deep, budget: budget)
            session.deep = deep
            try db.rows("UPDATE checkpoint SET value=?", [.blob(try encoder.encode(session))])
        } else if done && !action.isPaging {
            var hashes = [(String,Data?)]()
            try db.rows("SELECT path,stamp,size,reused \(pending) ORDER BY path LIMIT \(min(128,budget))") { row in
                try CarePacing.checkpoint()
                progress("Fingerprinting local candidates", hashes.count)
                let file = try current(row)
                if similar {
                    let id = try file.flatMap { try SimilarImages.index($0, db: db, reuse: row.integer(3) == 1) }
                    hashes.append((row.text(0), id))
                } else {
                    hashes.append((row.text(0), file.flatMap { try? Duplicates.fingerprint($0) }))
                }
                try Task.checkCancellation()
                return true
            }
            for (path, digest) in hashes {
                if let digest {
                    try db.rows("UPDATE entries SET digest=? WHERE path=?", [.blob(digest),.text(path)])
                } else {
                    try db.rows("UPDATE entries SET failed=1,reused=0 WHERE path=?", [.text(path)])
                }
            }
        }
        var report = Report(scope: similar ? .similar(root) : .duplicates(root), home: home)
        report.folders = [(root, session.directory)]
        report.examined = cursor.examined
        report.ignored = cursor.ignored
        report.excluded = cursor.excluded
        report.accessDenied = cursor.denied
        report.skipped = cursor.skipped + (try count("SELECT count(*) FROM entries WHERE failed=1 AND seen=1"))
        let remaining = done ? try count("SELECT count(*) \(pending)") : 0
        let ready = done && remaining == 0
        if ready, session.checkingDraft == true, let draft = session.draft {
            let checked = try draft.compatible(root, scanner: self, db: db, deep: session.deep != nil)
            session.draft = checked.count > 0 ? checked : nil
            session.checkingDraft = nil
            try db.rows("UPDATE checkpoint SET value=?", [.blob(try encoder.encode(session))])
        }
        var having = "count(*)>1"
        var args = [ReviewDatabase.Value]()
        let term = query.text.trimmingCharacters(in: .whitespacesAndNewlines)
        if !term.isEmpty {
            having += " AND max(instr(lower(path),lower(?)))>0"
            args.append(.text(term))
        }
        switch query.filter {
        case .all: break
        case .screenshots, .photos:
            guard similar else { throw SpaceInventory.Failure.selection }
            having += " AND min((SELECT screen FROM visual WHERE visual.path=entries.path))=\(query.filter == .screenshots ? 1 : 0)"
        case .megabyte: having += " AND max(size)>=1048576"
        case .split: having += " AND count(*)>128"
        case .large: having += " AND min(size)>=100000000"
        }
        let grouped = """
            SELECT digest,count(*) AS copies,sum(bytes)-max(bytes) AS savings,
                   (count(*)+125)/127 AS parts,min(path) AS firstPath
            FROM entries WHERE seen=1 AND digest IS NOT NULL GROUP BY digest HAVING \(having)
            """
        var groups = 0, oversized = 0, sections = 0
        if ready {
            try db.rows("SELECT count(*),sum(copies>128),sum(parts) FROM (\(grouped))",args) {
                groups = $0.integer(0); oversized = $0.integer(1); sections = $0.integer(2)
                return false
            }
        }
        let pages = max(1, (sections+7)/8)
        let page = min(pages-1, max(0, requested))
        if groups > 0 {
            // Rank whole groups on disk. Every slice uses the same first path as its locked keeper.
            var skip = page * 8, left = 8
            let order: String = switch query.order ?? .savings {
            case .savings: "savings DESC"
            case .copies: "copies DESC"
            case .path: "firstPath"
            }
            try db.rows("\(grouped) ORDER BY \(order),digest", args) { key in
                guard let digest = key.data(0) else { throw ReviewDatabase.Problem.storage }
                let parts = key.integer(3)
                if skip >= parts { skip -= parts; return true }
                let start = skip
                skip = 0
                for part in start..<min(parts, start+left) {
                    left -= 1
                    var files = [FileItem]()
                    var stale = false
                    func collect(_ row: ReviewDatabase.Record) throws -> Bool {
                        if let file = try current(row) { files.append(file) } else { stale = true }
                        return true
                    }
                    let sql = "SELECT path,stamp,size FROM entries WHERE seen=1 AND digest=? ORDER BY path"
                    try db.rows(sql + " LIMIT 1", [.blob(digest)], visit: collect)
                    try db.rows(sql + " LIMIT 127 OFFSET \(1+part*127)", [.blob(digest)], visit: collect)
                    guard !stale, files.count > 1, let first = files.first else {
                        report.skip("Group changed. Refresh the index.")
                        continue
                    }
                    var uncertain = false
                    for file in files.dropFirst() {
                        try CarePacing.checkpoint()
                        if similar {
                            if try Duplicates.identical(first, file) {
                                report.imageConfidence[file.url] = .exact
                            } else if SimilarImages.matches(first, file) {
                                report.imageConfidence[file.url] = .strong
                            } else if session.deep != nil, let a = SimilarImages.Fingerprint(first), let b = SimilarImages.Fingerprint(file),
                                      SimilarImages.transformed(a,b), file.isCurrent(), first.isCurrent() {
                                report.imageConfidence[file.url] = .possible
                                uncertain = true
                            } else { stale = true; break }
                        } else if (try? Duplicates.identical(first, file)) != true { stale = true; break }
                    }
                    if stale { report.skip("A comparison could not be verified. Refresh the index."); continue }
                    if similar {
                        for file in files {
                            try CarePacing.checkpoint()
                            guard let preview = SimilarImages.preview(file, maxPixelSize: 128) else { stale = true; break }
                            report.photoDetails[file.url] = PhotoQuality(preview.image, width: preview.width, height: preview.height,
                                                                       screenshot: SimilarImages.isScreenshot(file))
                        }
                        if stale { report.skip("Image changed. Refresh the index."); continue }
                    }
                    let protection = similar ? nil : try Duplicates.protection(in: files)
                    let suffix = parts > 1 ? " · section \(part+1) of \(parts)" : ""
                    var group = Group(kind: similar ? .similar : .copies, title: first.url.lastPathComponent + suffix, files: files, copyProtection: protection)
                    if parts > 1 || uncertain || (similar && session.deep != nil) { group.splitKeeper = first.url }
                    report.groups.append(group)
                }
                return left > 0
            }
        }
        report.duplicateIndex = try DuplicateIndex(similar: similar, deepComparisons: session.deep?.comparisons,
            limited: similar && done && session.deep == nil ? count("SELECT count(*) FROM visual WHERE limited=1") : 0, query: query, reusedComparisons: session.deep?.reused ?? 0, hasDraft: session.draft != nil, savedCount: session.draft?.count ?? 0, restored: restored,
            sections: sections, checked: count("SELECT count(*) FROM entries WHERE seen=1 AND digest IS NOT NULL"),
            inventoryDone: done, remaining: remaining,
            reused: count("SELECT count(*) FROM entries WHERE seen=1 AND reused=1"), indexed: similar ? count("SELECT count(*) FROM entries WHERE seen=1") : cursor.eligible,
            candidates: groups, oversized: oversized, page: page, pages: pages, started: session.started)
        try Task.checkCancellation()
        guard directoryInfo(root).map(Stamp.init) == session.directory else { throw SpaceInventory.Failure.changed }
        try db.run("COMMIT")
        return report
    }
}

private extension DuplicateIndex.Action {
    var isPaging: Bool {
        switch self { case .page, .save, .restore, .discard: true; default: false }
    }
    var changesDraft: Bool {
        switch self { case .save, .discard: true; default: false }
    }
}
