import Foundation

/// A checkpoint can nominate candidates. Only freshly compared files enter the normal Trash review.
public struct DuplicateIndex: Sendable {
    public enum Action: Sendable { case resume, refresh, page(Int), forget }
    public let inventoryDone: Bool
    public let remaining, reused, indexed, candidates, oversized, page, pages: Int
    public let started: Date
    public var complete: Bool { inventoryDone && remaining == 0 }
    struct Session: Codable {
        let root: URL
        let directory: Stamp
        let rules: [String]
        let started: Date
        var cursor = ExplorerFolderReview.Checkpoint()
    }
}

extension Scanner {
    public func duplicatePass(_ root: URL?, action: DuplicateIndex.Action, limit: Int = 2000, now: Date = .now,
                              progress: @Sendable (String, Int) -> Void = { _,_ in }) throws -> Report? {
        let db = try SupportFile(home: home, filename: "Duplicates.sqlite").reviewDatabase()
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
        let clear = "DELETE FROM checkpoint; DELETE FROM entries;"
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
        if restart {
            try db.run("DELETE FROM entries WHERE seen=0; UPDATE entries SET seen=0,failed=0,reused=0")
            saved = nil
        }
        var session = saved ?? DuplicateIndex.Session(root: root, directory: Stamp(directory), rules: ignored.paths, started: now)
        guard session.directory == Stamp(directory) else { throw SpaceInventory.Failure.changed }
        let budget = min(2000, max(1,limit))
        let requested: Int
        if case .page(let n) = action { requested = n } else {
            requested = 0
            if session.cursor.batches == 0 || !session.cursor.positions.isEmpty {
                progress("Indexing local files", session.cursor.examined)
                let (cursor, batch, _, _) = try ExplorerFolderReview.discover(root, scanner: self, limit: budget,
                                                                             start: session.cursor, duplicates: true)
                for file in batch.files {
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
                  permitsExplorer(file), permitsMove(from: url.deletingLastPathComponent(), scope: .duplicates(root))
            else { return nil }
            return file
        }
        let pending = """
            FROM entries WHERE seen=1 AND failed=0 AND digest IS NULL AND EXISTS
            (SELECT 1 FROM entries b WHERE b.seen=1 AND b.size=entries.size AND b.path!=entries.path)
            """
        if done && !action.isPaging {
            var hashes = [(String,Data?)]()
            try db.rows("SELECT path,stamp,size \(pending) LIMIT \(min(128,budget))") { row in
                try CarePacing.checkpoint()
                progress("Fingerprinting local candidates", hashes.count)
                let file = try current(row)
                hashes.append((row.text(0), file.flatMap { try? Duplicates.fingerprint($0) }))
                try Task.checkCancellation()
                return true
            }
            for (path, digest) in hashes {
                if let digest {
                    try db.rows("UPDATE entries SET digest=? WHERE path=?", [.blob(digest),.text(path)])
                } else {
                    try db.rows("UPDATE entries SET failed=1 WHERE path=?", [.text(path)])
                }
            }
        }
        var report = Report(scope: .duplicates(root), home: home)
        report.folders = [(root, session.directory)]
        report.examined = cursor.examined
        report.ignored = cursor.ignored
        report.excluded = cursor.excluded
        report.accessDenied = cursor.denied
        report.skipped = cursor.skipped + (try count("SELECT count(*) FROM entries WHERE failed=1 AND seen=1"))
        let remaining = done ? try count("SELECT count(*) \(pending)") : 0
        let grouped = "FROM entries WHERE seen=1 AND digest IS NOT NULL GROUP BY digest HAVING count(*)"
        let ready = done && remaining == 0
        let groups = ready ? try count("SELECT count(*) FROM (SELECT digest \(grouped) BETWEEN 2 AND 128)") : 0
        let oversized = ready ? try count("SELECT count(*) FROM (SELECT digest \(grouped)>128)") : 0
        let pages = max(1, (groups + 7) / 8)
        let page = min(pages-1, max(0, requested))
        if groups > 0 {
            try db.rows("SELECT digest \(grouped) BETWEEN 2 AND 128 ORDER BY sum(bytes)-max(bytes) DESC,digest LIMIT 8 OFFSET \(page*8)") { key in
                guard let digest = key.data(0) else { throw ReviewDatabase.Problem.storage }
                var files = [FileItem]()
                var stale = false
                try db.rows("SELECT path,stamp,size FROM entries WHERE seen=1 AND digest=? ORDER BY path", [.blob(digest)]) {
                    if let file = try current($0) { files.append(file) } else { stale = true }
                    return true
                }
                guard !stale, let first = files.first else { report.skip("Group changed. Refresh the index."); return true }
                for file in files.dropFirst() {
                    try CarePacing.checkpoint()
                    guard (try? Duplicates.identical(first, file)) == true else {
                        report.skip("A comparison could not be verified. Refresh the index.")
                        return true
                    }
                }
                let protection = try Duplicates.protection(in: files)
                report.groups.append(Group(kind: .copies, title: first.url.lastPathComponent, files: files, copyProtection: protection))
                return true
            }
        }
        report.duplicateIndex = try DuplicateIndex(inventoryDone: done, remaining: remaining,
            reused: count("SELECT count(*) FROM entries WHERE seen=1 AND reused=1"), indexed: cursor.eligible,
            candidates: groups, oversized: oversized, page: page, pages: pages, started: session.started)
        try Task.checkCancellation()
        guard directoryInfo(root).map(Stamp.init) == session.directory else { throw SpaceInventory.Failure.changed }
        try db.run("COMMIT")
        return report
    }
}

private extension DuplicateIndex.Action {
    var isPaging: Bool { if case .page = self { true } else { false } }
}
