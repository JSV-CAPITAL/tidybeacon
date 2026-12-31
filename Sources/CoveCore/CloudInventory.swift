import os
import Darwin
import Foundation

/// Saved results are hints. A separate metadata check must precede confirmation.
public struct CloudInventory: Sendable {
    public struct Query: Equatable, Sendable {
        public enum Filter: String, CaseIterable, Sendable {
            case all = "All files", eligible = "iCloud downloads", recommended = "Large or old downloads"
            case online = "Online only", guided = "Check in Finder", protected = "Protected"
        }
        public enum Order: String, CaseIterable, Sendable {
            case size = "Largest local", name = "Name", oldest = "Oldest modified", newest = "Newest modified"
        }
        public var mapOpen = false
        public var folder: String?
        public var directOnly = false
        public var mapPage = 0
        public var goalGap: Int64?
        public var search = ""
        public var account: String?
        public var filter = Filter.all
        public var order = Order.size
        public init() {}
    }
    public struct Branch: Sendable, Identifiable {
        public let id: String
        public let direct: Bool
        public let local, eligible, guided, protected: Int64
        public let online: Int
        public let previous: Int64?
    }
    public let branches: [Branch]
    public let moreBranches: Bool
    public let query: Query
    public let eligibleBytes, matchedBytes: Int64
    public let online, pendingDetails: Int
    public enum Action: Sendable { case resume, refresh, compare, page, forget }
    public struct Account: Sendable, Identifiable {
        public let id: String
        public let local: Int64
        public let previous: Int64?
        public let previousDate: Date?
        public let trend: [Int64]
    }
    public struct Row: Sendable, Identifiable {
        public let file: CloudFile
        public let peer: URL?
        public var id: URL { file.url }
    }
    public let accounts: [Account]
    public let rows: [Row]
    public let examined, skipped, folders, candidates, compared, failed, pairs, reused: Int
    public let page, count: Int
    public let copiesOnly: Bool
    public let started: Date
    public var last: Int { max(0, count - 1) / 100 }
}

extension CloudStorage {
    // No provider reads for clearing saved state. Never persist approvals or file contents.
    public func inventory(home: URL, ignoring rules: IgnoreList, action: CloudInventory.Action,
                          page: Int = 0, copiesOnly: Bool = false, query: CloudInventory.Query = .init(), limit: Int = 2000, now: Date = .now,
                          progress: @Sendable (String, Int) -> Void = { _,_ in }) throws -> CloudInventory? {
        let db = try SupportFile(home: home, filename: "CloudInventory.sqlite").reviewDatabase()
        try db.run("""
            PRAGMA max_page_count=131072;
            PRAGMA secure_delete=ON;
            CREATE TABLE IF NOT EXISTS session(start INTEGER, gaps INTEGER, rules BLOB, finished INTEGER);
            CREATE TABLE IF NOT EXISTS dirs(path TEXT PRIMARY KEY, root TEXT, done INTEGER);
            CREATE TABLE IF NOT EXISTS files(path TEXT PRIMARY KEY, root TEXT, data BLOB, bytes INTEGER,
                size INTEGER, seen INTEGER, digest BLOB, checked INTEGER, peer TEXT, reused INTEGER);
            CREATE TABLE IF NOT EXISTS details(path TEXT PRIMARY KEY, name TEXT, search TEXT, modified INTEGER, kind TEXT);
            CREATE INDEX IF NOT EXISTS sizes ON files(seen,size,path);
            CREATE INDEX IF NOT EXISTS hashes ON files(digest,seen);
            CREATE INDEX IF NOT EXISTS waiting ON files(seen,checked);
            CREATE TABLE IF NOT EXISTS omitted(path TEXT PRIMARY KEY);
            CREATE INDEX IF NOT EXISTS work ON dirs(done);
            CREATE TABLE IF NOT EXISTS history(root TEXT, time INTEGER, bytes INTEGER);
            CREATE TABLE IF NOT EXISTS folderHistory(root TEXT,folder TEXT,time INTEGER,bytes INTEGER,
                PRIMARY KEY(root,folder,time)) WITHOUT ROWID;
            CREATE INDEX IF NOT EXISTS recent ON history(root,time);
            BEGIN IMMEDIATE;
            """)
        defer { try? db.run("ROLLBACK") }
        let clock = Int(now.timeIntervalSince1970)
        let clear = "DELETE FROM details; DELETE FROM session; DELETE FROM omitted; DELETE FROM dirs; DELETE FROM files; DELETE FROM folderHistory; DELETE FROM history;"
        if action == .forget {
            try db.run(clear + " COMMIT")
            return nil
        }
        let policy = IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES
        let old = getiopolicy_np(policy, IOPOL_SCOPE_THREAD)
        guard old >= 0, setiopolicy_np(policy, IOPOL_SCOPE_THREAD, IOPOL_MATERIALIZE_DATALESS_FILES_OFF) == 0 else {
            throw CloudError.unsafeRead
        }
        defer { _ = setiopolicy_np(policy, IOPOL_SCOPE_THREAD, old) }
        guard getiopolicy_np(policy, IOPOL_SCOPE_THREAD) == IOPOL_MATERIALIZE_DATALESS_FILES_OFF else { throw CloudError.unsafeRead }
        var gaps = 0
        let bases = try locations(nil, ignoring: rules, skipped: &gaps)
        let roots = Dictionary(bases.map { ($0.0.path, CloudAccount(root: $0.0, provider: $0.1)) }, uniquingKeysWith: { a,_ in a })
        let scope = try JSONEncoder().encode([rules.paths, roots.keys.sorted()])
        var start = 0
        var previousScope: Data?
        var finished = false
        try db.rows("SELECT * FROM session") { row in
            start = row.integer(0)
            previousScope = row.data(2)
            finished = row.integer(3) != 0
            return false
        }
        if start <= clock - 604800 || start > clock || previousScope != scope {
            try db.run(clear)
            start = 0
        }
        try db.run("DELETE FROM history WHERE time <= \(clock - 604800); DELETE FROM folderHistory WHERE time <= \(clock - 604800)")
        let reset = start == 0 || action == .refresh
        if reset {
            // Don't carry stale records through a second interrupted refresh.
            try db.run("DELETE FROM details; DELETE FROM files WHERE seen=0; UPDATE files SET seen=0, checked=0, peer=NULL,reused=0; DELETE FROM omitted; DELETE FROM dirs; DELETE FROM session")
            start = clock
            finished = false
            try db.rows("INSERT INTO session VALUES(\(clock),\(gaps),?,0)", [.blob(scope)])
            for key in roots.keys {
                try db.rows("INSERT INTO dirs VALUES(?,?,0)", [.text(key), .text(key)])
            }
        }
        func scalar(_ sql: String, _ args: [ReviewDatabase.Value] = []) throws -> Int {
            var value = 0
            try db.rows(sql, args) { value = $0.integer(0); return false }
            return value
        }
        let budget = min(10000, max(1, limit))
        if !finished && (reset || action == .resume) {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            var visited = 0
            var missed = 0
            while visited < budget {
                try CarePacing.checkpoint()
                var directory: (String,String)?
                try db.rows("SELECT path,root FROM dirs WHERE done=0 LIMIT 1") {
                    directory = ($0.text(0), $0.text(1)); return false
                }
                guard let (path, root) = directory else { break }
                let dir = URL(filePath: path, directoryHint: .isDirectory)
                let errors = OSAllocatedUnfairLock(initialState: 0)
                let arg: [ReviewDatabase.Value] = [.text(path)]
                visited += 1
                guard let account = roots[root], !rules.contains(dir), !dir.pathComponents.contains(".."),
                      let device = safeFolder(dir, under: account.root),
                      let iterator = FileManager.default.enumerator(at: dir, includingPropertiesForKeys: [],
                            options: [.skipsHiddenFiles, .skipsSubdirectoryDescendants],
                            errorHandler: { _, _ in errors.withLock { $0 += 1 }; return false }) else {
                    missed += 1
                    try db.rows("UPDATE dirs SET done=1 WHERE path=?", arg)
                    continue
                }
                let local = (try? account.root.resourceValues(forKeys: [.volumeIsLocalKey]).volumeIsLocal) == true
                var ended = true
                while let url = iterator.nextObject() as? URL {
                    try CarePacing.checkpoint()
                    if rules.contains(url) { continue }
                    let key: [ReviewDatabase.Value] = [.text(url.path)]
                    if try scalar("SELECT 1 FROM files WHERE path=? AND seen=1",key) == 1 { continue }
                    if try scalar("SELECT 1 FROM dirs WHERE path=?",key) == 1 { continue }
                    if try scalar("SELECT 1 FROM omitted WHERE path=?",key) == 1 { continue }
                    visited += 1
                    if visited.isMultiple(of: 64) { progress("Indexing cloud metadata", visited) }
                    let info = metadata(url)
                    if let info, info.st_dev == device, info.st_mode & S_IFMT == S_IFDIR {
                        try db.rows("INSERT INTO dirs VALUES(?,?,0)", [.text(url.path),.text(root)])
                    } else if let info, info.st_dev == device, let file = inspect(url, info: info, account: account) {
                        let data = try encoder.encode(file)
                        let size = file.suggested && local ? file.size : 0
                        try db.rows("""
                            INSERT INTO files VALUES(?,?,?,\(file.allocated),\(size),1,NULL,0,NULL,0)
                            ON CONFLICT(path) DO UPDATE SET seen=1,bytes=excluded.bytes,size=excluded.size,
                            reused=(data=excluded.data AND digest IS NOT NULL),
                            digest=CASE WHEN data=excluded.data THEN digest END,data=excluded.data
                            """, [.text(url.path),.text(root),.blob(data)])
                    } else {
                        try db.rows("INSERT INTO omitted VALUES(?)", key)
                        missed += 1
                    }
                    if visited >= max(2,budget) { ended = false; break }
                }
                missed += errors.withLock { $0 }
                if ended { try db.rows("UPDATE dirs SET done=1 WHERE path=?", arg) }
            }
            try db.run("UPDATE session SET gaps=gaps+\(missed)")
            if try scalar("SELECT count(*) FROM dirs WHERE done=0") == 0 {
                try db.run("DELETE FROM files WHERE seen=0; UPDATE session SET finished=1")
                finished = true
                if try scalar("SELECT gaps FROM session") == 0 {
                    // Each complete reading contributes once per ancestor. Never persist partial growth.
                    try db.run("""
                        WITH RECURSIVE levels(root,folder,rest,bytes) AS (
                            SELECT root,root,substr(path,length(root)+2),bytes FROM files WHERE seen=1
                            UNION ALL
                            SELECT root,folder||'/'||substr(rest,1,instr(rest,'/')-1),substr(rest,instr(rest,'/')+1),bytes
                            FROM levels WHERE instr(rest,'/')>0
                        )
                        INSERT OR REPLACE INTO folderHistory
                            SELECT root,folder,\(start),sum(bytes) FROM levels GROUP BY root,folder;
                        """)
                    for root in roots.keys {
                        try db.rows("INSERT INTO history SELECT ?,\(start),coalesce(sum(bytes),0) FROM files WHERE root=?", [.text(root),.text(root)])
                    }
                }
            }
        }
        func decode(_ row: ReviewDatabase.Record) throws -> CloudFile {
            guard let data = row.data(0) else { throw ReviewDatabase.Problem.storage }
            let file = try JSONDecoder().decode(CloudFile.self, from: data)
            guard roots[file.account.root.path] == file.account, file.url.path == row.text(1),
                  !rules.contains(file.url), file.url.pathComponents.starts(with: file.account.root.pathComponents),
                  !file.url.pathComponents.contains("..") else { throw ReviewDatabase.Problem.storage }
            return file
        }
        func fresh(_ file: CloudFile) -> FileItem? {
            guard file.suggested, let device = safeFolder(file.url.deletingLastPathComponent(), under: file.account.root),
                  let info = metadata(file.url), info.st_dev == device, Stamp(info) == file.stamp,
                  inspect(file.url, info: info, account: file.account) == file else { return nil }
            return FileItem(file.url, info: info)
        }
        let candidate = "seen=1 AND size>0 AND EXISTS(SELECT 1 FROM files b WHERE b.seen=1 AND b.size=files.size AND b.path!=files.path)"
        if action == .compare && finished {
            for n in 0..<min(128,budget) {
                try CarePacing.checkpoint()
                var target: CloudFile?
                var digest: Data?
                try db.rows("SELECT data,path,digest FROM files WHERE checked=0 AND \(candidate) LIMIT 1") {
                    target = try decode($0); digest = $0.data(2); return false
                }
                guard let target else { break }
                progress("Checking local copies", n)
                let path = target.url.path
                guard let item = fresh(target), let hash = digest ?? (try? Duplicates.fingerprint(item)) else {
                    try Task.checkCancellation()
                    try db.rows("UPDATE files SET checked=-1,digest=NULL WHERE path=?", [.text(path)])
                    continue
                }
                var peer: URL?
                try db.rows("SELECT data,path FROM files WHERE seen=1 AND checked=1 AND digest=? AND peer IS NULL", [.blob(hash)]) {
                    let file = try decode($0)
                    if let other = fresh(file), try Duplicates.identical(item, other) { peer = file.url; return false }
                    return true
                }
                try db.rows("UPDATE files SET checked=1,digest=? WHERE path=?", [.blob(hash),.text(path)])
                if let peer { try db.rows("UPDATE files SET peer=? WHERE path=?", [.text(peer.path),.text(path)]) }
            }
        }
        // Fill missing search fields incrementally, including indexes made before 0.62.
        let missing = "FROM files LEFT JOIN details USING(path) WHERE seen=1 AND details.path IS NULL"
        var incoming = [CloudFile]()
        try db.rows("SELECT data,files.path \(missing) LIMIT \(budget)") {
            incoming.append(try decode($0))
            return true
        }
        for file in incoming {
            try CarePacing.checkpoint()
            let kind = file.canRelease ? "eligible" : file.status == .cloudOnly ? "online" : file.suggested ? "guided" : "protected"
            try db.rows("INSERT INTO details VALUES(?,?,?,\(Int(file.modified.timeIntervalSince1970)),?)",
                        [.text(file.url.path), .text(file.url.lastPathComponent.lowercased()),
                         .text(file.url.path.lowercased()), .text(kind)])
        }
        var condition = "FROM files JOIN details USING(path) WHERE seen=1"
        var values = [ReviewDatabase.Value]()
        if copiesOnly { condition += " AND peer IS NOT NULL" }
        if let account = query.account { condition += " AND root=?"; values.append(.text(account)) }
        if let folder = query.folder {
            condition += " AND instr(files.path,?)=1"
            values.append(.text(folder + "/"))
            if query.directOnly {
                condition += " AND instr(substr(files.path,length(?)+2),'/')=0"
                values.append(.text(folder))
            }
        }
        let term = query.search.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if !term.isEmpty { condition += " AND instr(search,?)>0"; values.append(.text(term)) }
        switch query.filter {
        case .all: break
        case .eligible: condition += " AND kind='eligible'"
        case .online: condition += " AND kind='online'"
        case .guided: condition += " AND kind='guided'"
        case .protected: condition += " AND kind='protected'"
        case .recommended:
            condition += " AND kind='eligible' AND (bytes>=100000000 OR modified<=\(clock-90*86400))"
        }
        var order = switch query.order {
        case .size: "bytes DESC"
        case .oldest: "modified ASC"
        case .newest: "modified DESC"
        case .name: "name ASC"
        }
        if let gap = query.goalGap, gap > 0 {
            condition += " AND kind='eligible'"
            order = "abs(bytes-\(gap)),bytes DESC"
        }
        let count = try scalar("SELECT count(*) \(condition)",values)
        let number = min(max(0,page), max(0,count-1)/100)
        var rows = [CloudInventory.Row]()
        try db.rows("SELECT data,files.path,peer \(condition) ORDER BY \(order),files.path LIMIT 100 OFFSET \(number*100)",values) {
            let file = try decode($0)
            let peer = $0.text(2)
            rows.append(.init(file: file, peer: peer.isEmpty ? nil : URL(filePath: peer, directoryHint: .notDirectory)))
            return true
        }
        var accounts = [CloudInventory.Account]()
        for root in roots.keys.sorted() {
            var previous: Int64?
            var previousDate: Date?
            try db.rows("SELECT bytes,time FROM history WHERE root=? AND time<\(start) ORDER BY time DESC LIMIT 1",[.text(root)]) {
                previous = Int64($0.integer(0)); previousDate = Date(timeIntervalSince1970: Double($0.integer(1))); return false
            }
            let bytes = try scalar("SELECT sum(bytes) FROM files WHERE root=? AND seen=1",[.text(root)])
            var trend = [Int64]()
            try db.rows("SELECT bytes FROM history WHERE root=? ORDER BY time DESC,rowid DESC LIMIT 7", [.text(root)]) {
                trend.append(Int64($0.integer(0)))
                return true
            }
            accounts.append(.init(id: root, local: Int64(bytes), previous: previous, previousDate: previousDate, trend: trend.reversed()))
        }
        if finished, try scalar("SELECT gaps FROM session") == 0 {
            accounts.sort { ($0.local - ($0.previous ?? $0.local)) > ($1.local - ($1.previous ?? $1.local)) }
        }
        let missingCount = try scalar("SELECT count(*) \(missing)")
        let comparable = try scalar("SELECT gaps FROM session") == 0 && finished && missingCount == 0
        let map = try CloudInventory.breakdown(db, query: query, start: start, comparable: comparable)
        let report = try CloudInventory(branches: Array(map.prefix(12)), moreBranches: map.count > 12, query: query,
            eligibleBytes: Int64(scalar("SELECT sum(bytes) \(condition) AND kind='eligible'",values)),
            matchedBytes: Int64(scalar("SELECT sum(bytes) FROM files WHERE seen=1 AND peer IS NOT NULL")),
            online: scalar("SELECT count(*) FROM files JOIN details USING(path) WHERE seen=1 AND kind='online'"),
            pendingDetails: missingCount, accounts: accounts, rows: rows,
            examined: scalar("SELECT count(*) FROM files WHERE seen=1"), skipped: scalar("SELECT gaps FROM session"),
            folders: scalar("SELECT count(*) FROM dirs WHERE done=0"),
            candidates: finished ? scalar("SELECT count(*) FROM files WHERE \(candidate)") : 0,
            compared: scalar("SELECT count(*) FROM files WHERE seen=1 AND checked=1"),
            failed: scalar("SELECT count(*) FROM files WHERE seen=1 AND checked=-1"),
            pairs: scalar("SELECT count(*) FROM files WHERE seen=1 AND peer IS NOT NULL"),
            reused: scalar("SELECT count(*) FROM files WHERE seen=1 AND reused=1"),
            page: number, count: count, copiesOnly: copiesOnly, started: Date(timeIntervalSince1970: Double(start)))
        try Task.checkCancellation()
        try db.run("COMMIT")
        return report
    }
}

extension CloudInventory {
    // One level only. The map is independent of file filters and copy-match totals.
    static func breakdown(_ db: ReviewDatabase, query: Query, start: Int, comparable: Bool) throws -> [Branch] {
        let folder = query.folder ?? query.account
        var rows = [Branch]()
        let sql = """
            WITH scoped AS (
                SELECT root,bytes,kind,substr(files.path,length(?1)+2) AS rest
                FROM files JOIN details USING(path) WHERE seen=1 AND
                  (?1='' OR (root=?2 AND instr(files.path,?1||'/')=1))
            ), children AS (
                SELECT root,bytes,kind,CASE WHEN ?1='' THEN root
                    WHEN instr(rest,'/')=0 THEN ''
                    ELSE ?1||'/'||substr(rest,1,instr(rest,'/')-1) END AS child FROM scoped
            )
            SELECT child,sum(bytes),sum(CASE WHEN kind='eligible' THEN bytes ELSE 0 END),
                sum(CASE WHEN kind='guided' THEN bytes ELSE 0 END),sum(CASE WHEN kind='protected' THEN bytes ELSE 0 END),
                sum(kind='online'),root FROM children GROUP BY root,child
                ORDER BY sum(bytes) DESC,child LIMIT 13 OFFSET \(min(max(query.mapPage,0),Int.max/12)*12)
            """
        try db.rows(sql, [.text(folder ?? ""),.text(query.account ?? "")]) { row in
            let path = row.text(0), root = row.text(6)
            var prior: Int64?
            if comparable && !path.isEmpty {
                try db.rows("""
                    SELECT bytes FROM folderHistory WHERE root=?1 AND folder=?2 AND time=(
                      SELECT max(time) FROM history WHERE root=?1 AND time<\(start))
                    """, [.text(root),.text(path)]) {
                    prior = Int64($0.integer(0))
                    return false
                }
            }
            rows.append(Branch(id: path.isEmpty ? (folder ?? root) : path, direct: path.isEmpty,
                               local: Int64(row.integer(1)), eligible: Int64(row.integer(2)),
                               guided: Int64(row.integer(3)), protected: Int64(row.integer(4)),
                               online: row.integer(5), previous: prior))
            return true
        }
        return rows
    }
}
