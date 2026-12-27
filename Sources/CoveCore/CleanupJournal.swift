import Foundation
import os

/// Only results are durable. Never persist a list of instructions to repeat on relaunch.
public struct InterruptedCleanup: Codable, Sendable {
    public let source: String
    public let date: Date
    public let planned: Int
    public let recorded: Int
}

public final class CleanupJournal: Sendable {
    struct Header: Codable {
        let id: UUID
        let source: String
        let date: Date
        let planned: Int
    }

    let header: Header
    private let file: SupportFile
    private let state: OSAllocatedUnfairLock<(stamp: Stamp?, count: Int)>
    public var failed: Bool { state.withLock { $0.stamp == nil } }
    public var count: Int { state.withLock { $0.count } }

    init(file: SupportFile, source: String, planned: Int) throws {
        guard planned > 0, !source.isEmpty, source.utf8.count <= 128 else { throw SupportFile.Failure.storage }
        self.file = file
        header = Header(id: UUID(), source: source, date: .now, planned: planned)
        state = OSAllocatedUnfairLock(initialState: (try file.write(Self.line(header), replacing: nil), 0))
    }

    private static func line(_ value: some Encodable) throws -> Data {
        var data = try JSONEncoder().encode(value)
        data.append(10)
        return data
    }

    public func record(_ entry: ActivityRecord) {
        state.withLock { state in
            guard let old = state.stamp else { return }
            state.stamp = try? file.append(Self.line(entry), after: old)
            state.count += 1
        }
    }

    func remove() throws {
        guard let stamp = state.withLock({ $0.stamp }) else { throw SupportFile.Failure.storage }
        try file.forget(stamp)
    }

    static func decode(_ data: Data) throws -> (Header, [ActivityRecord]) {
        // A process can exit mid-write. Ignore only the final unterminated line.
        guard let end = data.lastIndex(of: 10) else { throw SupportFile.Failure.storage }
        let lines = data[..<end].split(separator: 10, omittingEmptySubsequences: false)
        let decoder = JSONDecoder()
        guard let first = lines.first else { throw SupportFile.Failure.storage }
        let header = try decoder.decode(Header.self, from: first)
        guard header.planned > 0, lines.count - 1 <= header.planned, !header.source.isEmpty,
              header.source.utf8.count <= 128 else { throw SupportFile.Failure.storage }
        let entries = try lines.dropFirst().map { try decoder.decode(ActivityRecord.self, from: $0) }
        guard Set(entries.map(\.id)).count == entries.count else { throw SupportFile.Failure.storage }
        return (header, entries)
    }
}
