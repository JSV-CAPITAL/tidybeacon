import Darwin
import Foundation
import os

/// An interrupted move is evidence for review only. Never replay the operation.
public struct InterruptedCleanup: Codable, Sendable {
    public enum Outcome: String, Codable, Sendable { case verified, atSource, uncertain }
    public struct Review: Codable, Sendable {
        public let path: String
        public let outcome: Outcome
    }
    public let source: String
    public let date: Date
    public let planned: Int
    public let recorded: Int
    public let review: Review?
}

struct PendingMove: Codable {
    let path: String
    let moving: TrashRecovery.Ticket
    let bin: Stamp?
    let modified: Int
    let nanos: Int
    let mode: mode_t
    let flags: UInt32
    var finderOnly: Bool? = nil

    // A rename changes ctime and can change the filename. Match the object first,
    // then bind the normal recovery ticket to its new name and current stamp.
    func reconcile(home: URL, ignoring ignored: IgnoreList, date: Date,
                   entries: inout [ActivityRecord]) -> InterruptedCleanup.Outcome {
        // Some folder moves have no recoverable tree. Keep them out of both queues
        // after interruption, but never infer a restore ticket from a path.
        if finderOnly == true || (mode & S_IFMT == S_IFDIR && moving.tree == nil) { return .uncertain }
        guard let prior = TrashRecovery.reopen(moving, path: path, home: home),
              prior.original.lastPathComponent == moving.name, !prior.isIgnored(by: ignored),
              let parent = directoryInfo(prior.original.deletingLastPathComponent()),
              TrashRecovery.sameObject(moving.parent, parent) else { return .uncertain }
        if let source = metadata(prior.original) {
            return Stamp(source) == moving.file && source.st_uid == getuid() ? .atSource : .uncertain
        }
        guard errno == ENOENT, let bin,
              let (url, info) = try? TrashInventory(home: home, mounts: []).uniqueEntry(matching: moving.file, in: bin),
              info.st_size == moving.size, info.st_mode == mode, info.st_flags == flags,
              info.st_mtimespec.tv_sec == modified, info.st_mtimespec.tv_nsec == nanos else { return .uncertain }
        let ticket = TrashRecovery.Ticket(id: moving.id, name: url.lastPathComponent, parent: moving.parent,
                                         file: Stamp(info), size: moving.size, tree: moving.tree,
                                         app: moving.app, support: moving.support)
        guard let receipt = TrashRecovery.reopen(ticket, path: path, home: home) else { return .uncertain }
        let accompanying = entries.compactMap(\.recovery).first {
            $0.isAppBundle && $0.ticket.app == ticket.app && $0.unavailableReason(ignoring: ignored) == nil
        }
        guard receipt.unavailableReason(ignoring: ignored, accompanying: accompanying?.ticket.app) == nil
        else { return .uncertain }
        entries.append(ActivityRecord(.trash, title: receipt.original.lastPathComponent, receipt: receipt, date: date))
        return .verified
    }
}

public final class CleanupJournal: Sendable {
    @TaskLocal public static var current: CleanupJournal?

    struct Header: Codable {
        let id: UUID
        let source: String
        let date: Date
        let planned: Int
        var bulk: BulkCleanup? = nil
        // Rebuilt from synchronized journal lines, never trusted from the header.
        var deletion: TrashCheckpoint? = nil
        private enum CodingKeys: CodingKey { case id, source, date, planned, bulk }
    }

    let header: Header
    private let file: SupportFile
    private let state: OSAllocatedUnfairLock<(stamp: Stamp?, count: Int, deletion: TrashCheckpoint?)>
    public var failed: Bool { state.withLock { $0.stamp == nil } }
    public var count: Int { state.withLock { $0.count } }

    public var resumable: Bool { header.bulk != nil || continuing }
    private let continuing: Bool

    public var shouldPause: Bool {
        guard !failed else { return true }
        guard resumable else { return false }
        if FileUseChecks.current?.timedOut == true { return true }
        return (header.bulk?.planned ?? 0) > BulkCleanup.batchLimit && count >= BulkCleanup.batchLimit
    }

    init(file: SupportFile, source: String, planned: Int, bulk: BulkCleanup? = nil, continuing: Bool = false) throws {
        guard planned > 0, !source.isEmpty, source.utf8.count <= 128 else { throw SupportFile.Failure.storage }
        self.file = file
        self.continuing = continuing
        header = Header(id: UUID(), source: source, date: .now, planned: planned, bulk: bulk)
        state = OSAllocatedUnfairLock(initialState: (try file.write(Self.line(header), replacing: nil), 0, nil))
    }

    private static func line(_ value: some Encodable) throws -> Data {
        var data = try JSONEncoder().encode(value)
        data.append(10)
        return data
    }

    func prepareFolder(_ item: ToolItem) throws {
        guard let parent = directoryInfo(item.url.deletingLastPathComponent()),
              let before = directoryInfo(item.url), item.isCurrent() else { throw SupportFile.Failure.stale }
        try prepare(item.url, before: before, parent: parent)
        guard item.isCurrent() else { throw SupportFile.Failure.stale }
    }

    func prepare(_ source: URL, before: stat, parent: stat, tree: Data? = nil, app: AppRecovery? = nil,
                 support: Stamp? = nil, finderOnly: Bool = false) throws {
        let bin = file.home.appending(path: ".Trash", directoryHint: .isDirectory)
        let ticket = TrashRecovery.Ticket(id: UUID(), name: source.lastPathComponent, parent: Stamp(parent),
                                         file: Stamp(before), size: before.st_size, tree: tree, app: app, support: support)
        let pending = PendingMove(path: source.path, moving: ticket, bin: directoryInfo(bin).map(Stamp.init),
                                  modified: before.st_mtimespec.tv_sec, nanos: before.st_mtimespec.tv_nsec,
                                  mode: before.st_mode, flags: before.st_flags, finderOnly: finderOnly ? true : nil)
        try state.withLock { state in
            guard let old = state.stamp, state.count < header.planned else { throw SupportFile.Failure.stale }
            state.stamp = try? file.append(Self.line(pending), after: old, synchronize: true)
            guard state.stamp != nil else { throw SupportFile.Failure.storage }
        }
        // The durable write can take time. Reject a swap or cancellation before handing off the path.
        try FileUseChecks.checkCancellation()
        guard directoryInfo(source.deletingLastPathComponent()).map(Stamp.init) == ticket.parent,
              metadata(source).map(Stamp.init) == ticket.file else { throw SupportFile.Failure.stale }
    }

    var deletion: TrashCheckpoint? { state.withLock { $0.deletion } }

    func prepareDeletion(_ stage: TrashStage? = nil, at index: Int) throws {
        try state.withLock { state in
            guard let old = state.stamp, index == state.count, index < header.planned,
                  (stage == nil ? (index == 0 && state.deletion == nil) : state.deletion != nil),
                  state.deletion?.stage == nil else { throw SupportFile.Failure.stale }
            let checkpoint = TrashCheckpoint(batch: header.id, index: index, stage: stage)
            state.stamp = try? file.append(Self.line(checkpoint), after: old, synchronize: true)
            guard state.stamp != nil else { throw SupportFile.Failure.storage }
            state.deletion = checkpoint
        }
    }

    public func record(_ entry: ActivityRecord) {
        state.withLock { state in
            guard let old = state.stamp else { return }
            state.stamp = try? file.append(Self.line(entry), after: old, synchronize: state.deletion != nil)
            if entry.unresolvedDeletion != true { state.deletion?.stage = nil }
            state.count += 1
        }
    }

    func remove() throws {
        guard let stamp = state.withLock({ $0.stamp }) else { throw SupportFile.Failure.storage }
        try file.forget(stamp)
    }

    static func decode(_ data: Data) throws -> (Header, [ActivityRecord], PendingMove?) {
        // A process can exit mid-write. Ignore only the final unterminated line.
        guard let end = data.lastIndex(of: 10) else { throw SupportFile.Failure.storage }
        let lines = data[..<end].split(separator: 10, omittingEmptySubsequences: false)
        let decoder = JSONDecoder()
        guard let first = lines.first else { throw SupportFile.Failure.storage }
        var header = try decoder.decode(Header.self, from: first)
        guard header.planned > 0, !header.source.isEmpty,
              header.source.utf8.count <= 128 else { throw SupportFile.Failure.storage }
        var entries = [ActivityRecord]()
        var pending: PendingMove?
        for line in lines.dropFirst() {
            guard entries.count < header.planned else { throw SupportFile.Failure.storage }
            if let entry = try? decoder.decode(ActivityRecord.self, from: line) {
                if let pending, entry.kind != .trash || entry.detail != pending.path { throw SupportFile.Failure.storage }
                if let checkpoint = header.deletion {
                    guard entry.kind == .permanent, entry.failed || checkpoint.stage != nil,
                          entries.last?.unresolvedDeletion != true,
                          checkpoint.stage.map({ $0.original.path == entry.detail }) != false,
                          entry.unresolvedDeletion != true || (entry.failed && checkpoint.stage != nil)
                    else { throw SupportFile.Failure.storage }
                    if entry.unresolvedDeletion != true { header.deletion?.stage = nil }
                }
                entries.append(entry)
                pending = nil
            } else if let checkpoint = try? decoder.decode(TrashCheckpoint.self, from: line) {
                guard pending == nil, header.bulk == nil, checkpoint.batch == header.id,
                      checkpoint.index == entries.count, header.deletion?.stage == nil,
                      (checkpoint.stage == nil ? (entries.isEmpty && header.deletion == nil) : header.deletion != nil)
                else { throw SupportFile.Failure.storage }
                header.deletion = checkpoint
            } else {
                guard pending == nil, header.deletion == nil else { throw SupportFile.Failure.storage }
                pending = try decoder.decode(PendingMove.self, from: line)
            }
        }
        guard Set(entries.map(\.id)).count == entries.count else { throw SupportFile.Failure.storage }
        return (header, entries, pending)
    }
}
