import Foundation
import SQLite3

final class ReviewDatabase {
    enum Problem: LocalizedError {
        case storage
        var errorDescription: String? {
            "Couldn’t read or write the local review index. Check free space and rescan."
        }
    }
    private let db: OpaquePointer

    init(path: String = "") throws {
        var pointer: OpaquePointer?
        // SQLite opens the unnamed Photos file lazily when its cache spills to disk.
        let result = path.isEmpty ? sqlite3_open("", &pointer)
            : sqlite3_open_v2(path, &pointer, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_NOFOLLOW, nil)
        guard result == SQLITE_OK, let pointer else {
            sqlite3_close(pointer)
            throw Problem.storage
        }
        db = pointer
        if !path.isEmpty { sqlite3_limit(pointer, SQLITE_LIMIT_LENGTH, 1_048_576) }
        try run("""
            PRAGMA temp_store=FILE;
            PRAGMA cache_size=-2048;
            PRAGMA trusted_schema=OFF;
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
        func text(_ column: Int32) -> String { sqlite3_column_text(pointer, column).map { String(cString: $0) } ?? "" }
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
