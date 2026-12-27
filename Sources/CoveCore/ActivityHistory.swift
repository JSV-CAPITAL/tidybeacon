import Foundation

public struct ActivityRecord: Codable, Identifiable, Sendable {
    public enum Kind: String, Codable, Sendable {
        case trash, restore, cloud, docker, startupOn, startupOff, privacy, upgrade, permanent, definitions
    }

    public let id: UUID
    public let date: Date
    public let kind: Kind
    public let title: String
    public let detail: String?
    public let bytes: Int64?
    public let failed: Bool
    public let updateSkip: String?
    public let restoredID: UUID?
    public fileprivate(set) var cleanupID: UUID?
    private let ticket: TrashRecovery.Ticket?
    public private(set) var recovery: TrashRecovery?
    public private(set) var failure: String?

    // Diagnostic text may include command output. Keep it in memory only.
    private enum CodingKeys: CodingKey {
        case id, date, kind, title, detail, bytes, failed, restoredID, ticket, cleanupID, updateSkip
    }

    public init(_ kind: Kind, title: String, detail: String? = nil, bytes: Int64? = nil,
                failure: String? = nil, receipt: TrashRecovery? = nil, date: Date = .now, updateSkip: String? = nil) {
        id = UUID()
        self.date = date
        self.kind = kind
        self.title = title
        self.detail = receipt?.original.path ?? detail
        self.bytes = bytes
        self.failure = failure
        failed = failure != nil
        self.updateSkip = kind == .upgrade && !failed ? updateSkip : nil
        restoredID = kind == .restore && !failed ? receipt?.id : nil
        recovery = kind == .trash && !failed ? receipt : nil
        ticket = recovery?.ticket
    }

    fileprivate mutating func reopen(home: URL) throws {
        guard date.timeIntervalSince1970 > 0, date.timeIntervalSince1970.isFinite,
              (bytes ?? 0) >= 0, !title.isEmpty, restoredID == nil || (kind == .restore && !failed)
        else { throw CocoaError(.fileReadCorruptFile) }
        if let ticket {
            guard kind == .trash, !failed, let detail,
                  let receipt = TrashRecovery.reopen(ticket, path: detail, home: home),
                  receipt.original.lastPathComponent == title else {
                throw CocoaError(.fileReadCorruptFile)
            }
            recovery = receipt
        }
    }
}

public struct ActivityHistory: Sendable {
    private struct Archive: Codable {
        let version: Int
        let records: [ActivityRecord]
    }

    private let file: SupportFile
    private var stamp: Stamp?
    private var readable = true
    public private(set) var records: [ActivityRecord] = []
    public private(set) var warning: String?
    public var canClear: Bool { stamp != nil || (readable && !records.isEmpty) }
    private static let limit = 10_000
    private static let lifetime: TimeInterval = 30 * 86_400

    public static func load(home: URL = FileManager.default.homeDirectoryForCurrentUser, now: Date = .now) async -> Self {
        var history = Self(file: SupportFile(home: home, filename: "Activity.json"))
        do {
            let (stamp, data) = try history.file.read()
            history.stamp = stamp
            guard stamp != nil else { return history }
            guard let data else { throw CocoaError(.fileReadCorruptFile) }
            let archive = try JSONDecoder().decode(Archive.self, from: data)
            guard archive.version == 1, archive.records.count <= limit,
                  Set(archive.records.map(\.id)).count == archive.records.count else { throw CocoaError(.fileReadCorruptFile) }
            var rows = archive.records.filter { now.timeIntervalSince($0.date) < lifetime }
            for index in rows.indices { try rows[index].reopen(home: home) }
            history.records = rows
            if rows.count != archive.records.count { history.save() }
        } catch {
            history.readable = false
            history.warning = "Couldn’t read the saved history. New activity stays in this session. The saved file was left untouched."
        }
        return history
    }

    public func adding(_ entries: [ActivityRecord], now: Date = .now) async -> Self {
        var next = self
        // Even when one cleanup exceeds the archive limit, show every result until the next operation.
        var recent = Array(entries.reversed())
        // Earlier archives have no grouping. Never guess which moves belonged together by timestamp.
        for index in recent.indices where recent[index].kind == .trash {
            recent[index].cleanupID = entries.first?.id
        }
        recent.append(contentsOf: records)
        next.records = Array(recent.lazy.filter { now.timeIntervalSince($0.date) < Self.lifetime }
            .prefix(max(Self.limit, entries.count)))
        if next.readable { next.save() }
        return next
    }

    public func recoverable(cleanupID: UUID?, ignoring ignored: IgnoreList) throws -> [ActivityRecord] {
        var seen = Set(records.compactMap(\.restoredID))
        return try records.filter { record in
            try Task.checkCancellation()
            guard cleanupID == nil || cleanupID == record.cleanupID,
                  let file = record.recovery, seen.insert(file.id).inserted,
                  !file.isIgnored(by: ignored) else { return false }
            return file.canRestore
        }
    }

    private mutating func save() {
        do {
            if records.isEmpty {
                if let stamp { try file.forget(stamp) }
                stamp = nil
            } else {
                let data = try JSONEncoder().encode(Archive(version: 1, records: Array(records.prefix(Self.limit))))
                stamp = try file.write(data, replacing: stamp)
            }
            warning = records.count > Self.limit
                ? "Only the newest 10,000 entries were saved. Older results are visible until the next operation or quit."
                : nil
        } catch {
            warning = "Couldn’t save the latest history. Recent changes may be lost when you quit. Files in Trash remain available through Finder."
        }
    }

    public func cleared() async throws -> Self {
        if let stamp { try file.forget(stamp) }
        else if !readable { throw CocoaError(.fileWriteNoPermission) }
        return Self(file: file)
    }
}
