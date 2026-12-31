import Foundation

public struct ActivityRecord: Codable, Identifiable, Sendable {
    public enum Kind: String, Codable, Sendable {
        case trash, restore, cloud, docker, startupOn, startupOff, privacy, upgrade, permanent, definitions, photos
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
    public let deletedID: UUID?
    var unresolvedDeletion: Bool?
    public var resolvedReceiptID: UUID? { restoredID ?? deletedID }
    public fileprivate(set) var cleanupID: UUID?
    private let ticket: TrashRecovery.Ticket?
    public private(set) var recovery: TrashRecovery?
    public private(set) var failure: String?
    public internal(set) var fileUseFailure: FileUseFailure?
    // A held file has no successful move or recovery ticket. Count it only once in the
    // completion summary, while keeping the conservative failure flag in saved history.
    var skipped: Bool { updateSkip != nil || (failed && fileUseFailure != nil) }

    // Diagnostic text may include command output. Keep it in memory only.
    private enum CodingKeys: CodingKey {
        case id, date, kind, title, detail, bytes, failed, restoredID, deletedID, ticket, cleanupID, updateSkip, unresolvedDeletion
    }

    public init(_ kind: Kind, title: String, detail: String? = nil, bytes: Int64? = nil,
                failure: String? = nil, receipt: TrashRecovery? = nil, date: Date = .now, updateSkip: String? = nil) {
        id = UUID()
        self.date = date
        self.kind = kind
        self.title = title
        self.detail = kind == .permanent ? detail : receipt?.original.path ?? detail
        self.bytes = bytes
        self.failure = failure
        failed = failure != nil
        self.updateSkip = kind == .upgrade && !failed ? updateSkip : nil
        restoredID = kind == .restore && !failed ? receipt?.id : nil
        deletedID = kind == .permanent && !failed ? receipt?.id : nil
        recovery = kind == .trash && !failed ? receipt : nil
        ticket = recovery?.ticket
    }

    fileprivate mutating func reopen(home: URL) throws {
        guard date.timeIntervalSince1970 > 0, date.timeIntervalSince1970.isFinite,
              (bytes ?? 0) >= 0, !title.isEmpty, restoredID == nil || (kind == .restore && !failed),
              deletedID == nil || (kind == .permanent && !failed)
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
        let lastBatch: UUID?
        let interrupted: InterruptedCleanup?
        let retryQueue: RetryQueue?
        var remaining: Remaining? = nil
        var itinerary: Data? = nil
        var deletions: [TrashInterruption]? = nil
    }

    private struct Remaining: Codable {
        let batches: [BulkCleanup]
        init(_ batches: [BulkCleanup]) { self.batches = batches }
        init(from decoder: Decoder) throws { batches = (try? [BulkCleanup](from: decoder)) ?? [] }
        func encode(to encoder: Encoder) throws { try batches.encode(to: encoder) }
    }

    // Malformed or newer retry hints must never make unrelated Trash tickets unreadable.
    private struct RetryQueue: Codable {
        let groups: [CleanupRetry]

        init(_ groups: [CleanupRetry]) { self.groups = groups }
        init(from decoder: Decoder) throws { groups = (try? [CleanupRetry](from: decoder)) ?? [] }
        func encode(to encoder: Encoder) throws { try groups.encode(to: encoder) }
    }

    private let file: SupportFile
    private var journal: SupportFile { SupportFile(home: file.home, filename: "Cleanup.jsonl") }
    private var pending: Stamp?
    private var lastBatch: UUID?
    public private(set) var interrupted: InterruptedCleanup?
    public private(set) var trashInterruptions = [TrashInterruption]()
    private var stamp: Stamp?
    private var readable = true
    public private(set) var records: [ActivityRecord] = []
    private var savedTasks: CareItinerary?
    public var itinerary: CareItinerary? {
        guard let savedTasks, (0..<604800).contains(Date.now.timeIntervalSince(savedTasks.date)) else { return nil }
        return savedTasks
    }

    public func planning(_ plan: CarePlan, before: StorageTrend.Point?) async throws -> Self {
        guard plan.mixed, itinerary == nil, readable, pending == nil, try journal.read().stamp == nil
        else { throw SupportFile.Failure.stale }
        var next = self
        next.paused = remaining
        var id: UUID?
        if let cleanup = plan.cleanup {
            guard cleanup.count <= BulkCleanup.capacity - remaining.reduce(0, { $0 + $1.remaining }) else {
                throw SupportFile.Failure.tooLarge
            }
            let batch = try BulkCleanup(groups: CleanupRetry.smart(cleanup, results: nil), planned: cleanup.count)
            let paths = Set(batch.groups.flatMap { $0.items.map { $0.url.path } })
            guard remaining.allSatisfy({ $0.groups.allSatisfy { $0.items.allSatisfy { !paths.contains($0.url.path) } } })
            else { throw SupportFile.Failure.stale }
            next.paused.insert(batch, at: 0)
            id = batch.id
        }
        next.savedTasks = CareItinerary(plan, batch: id, before: before)
        guard try JSONEncoder().encode(next.paused).count <= SupportFile.limit / 2, next.save(requireRoom: true)
        else { throw SupportFile.Failure.storage }
        return next
    }

    // An interrupted attempt stays inspection-only even when there is no result record.
    public func reservingStep(_ id: UUID?) async throws -> Self {
        guard var tasks = itinerary, readable, pending == nil, try journal.read().stamp == nil
        else { throw SupportFile.Failure.stale }
        var next = self
        if let id {
            guard let index = tasks.steps.firstIndex(where: { $0.id == id && $0.state == .pending })
            else { throw SupportFile.Failure.stale }
            tasks.steps[index].state = .uncertain
            next.savedTasks = tasks
        } else {
            next.savedTasks = nil
            next.paused.removeAll { $0.id == tasks.batch }
        }
        guard next.save(requireRoom: true) else { throw SupportFile.Failure.storage }
        return next
    }

    private var paused = [BulkCleanup]()
    public var remaining: [BulkCleanup] {
        guard readable, pending == nil else { return [] }
        return paused.filter { $0.groups.allSatisfy { $0.expires > .now } }
    }
    private var retries = [CleanupRetry]()
    public var cleanupRetries: [CleanupRetry] {
        // An unresolved journal may contain the result of a previously blocked move.
        guard readable, pending == nil else { return [] }
        return retries.filter { $0.expires > .now }
    }
    public private(set) var warning: String?
    public var canClear: Bool { stamp != nil || pending != nil || (readable && !records.isEmpty) }
    private static let limit = 10_000
    private static let lifetime: TimeInterval = 30 * 86_400

    public static func load(home: URL = FileManager.default.homeDirectoryForCurrentUser, now: Date = .now,
                            ignoring ignored: IgnoreList = .init()) async -> Self {
        var history = Self(file: SupportFile(home: home, filename: "Activity.json"))
        do {
            let (stamp, data) = try history.file.read()
            history.stamp = stamp
            guard stamp != nil else {
                history.recover(now: now, ignoring: ignored)
                return history
            }
            guard let data else { throw CocoaError(.fileReadCorruptFile) }
            let archive = try JSONDecoder().decode(Archive.self, from: data)
            guard archive.version == 1, archive.records.count <= limit,
                  Set(archive.records.map(\.id)).count == archive.records.count else { throw CocoaError(.fileReadCorruptFile) }
            var rows = archive.records.filter { now.timeIntervalSince($0.date) < lifetime }
            for index in rows.indices { try rows[index].reopen(home: home) }
            history.records = rows
            let saved = archive.retryQueue?.groups ?? []
            history.retries = CleanupRetry.retained(saved, records: rows, now: now)
            let prior = archive.remaining?.batches ?? []
            var ids = Set<UUID>()
            history.paused = prior.filter { $0.valid(at: now) && ids.insert($0.id).inserted }
            if let data = archive.itinerary, let tasks = try? JSONDecoder().decode(CareItinerary.self, from: data),
               (0..<604800).contains(now.timeIntervalSince(tasks.date)),
               Set(tasks.steps.map(\.id)).count == tasks.steps.count {
                history.savedTasks = tasks
            }
            history.lastBatch = archive.lastBatch
            var deletionIDs = Set<UUID>()
            for var review in archive.deletions ?? [] where now.timeIntervalSince(review.date) < lifetime {
                guard review.unattempted >= 0, review.unattempted < Int.max, review.completed >= 0, review.failed >= 0,
                      deletionIDs.insert(review.id).inserted else { throw SupportFile.Failure.storage }
                review.recheck(home: home, ignoring: ignored)
                history.trashInterruptions.append(review)
            }
            if let notice = archive.interrupted, now.timeIntervalSince(notice.date) < lifetime {
                history.interrupted = notice
            }
            if (archive.itinerary != nil && history.savedTasks == nil) || (archive.deletions?.count ?? 0) != history.trashInterruptions.count || prior.count != history.paused.count || rows.count != archive.records.count || saved.reduce(0, { $0 + $1.count }) != history.retries.reduce(0, { $0 + $1.count }) {
                history.save()
            }
            history.recover(now: now, ignoring: ignored)
        } catch {
            history.readable = false
            history.pending = try? history.journal.read().stamp
            history.warning = "Couldn’t read the saved history. New activity stays in this session. The saved file was left untouched."
        }
        return history
    }

    /// Store review hints only. Each page goes through the ordinary untouched-item confirmation.
    public func queuingExplorer(_ selection: ExplorerSelection, using scanner: Scanner) async throws -> Self {
        guard readable, pending == nil, scanner.home == file.home, try journal.read().stamp == nil,
              selection.count > 1, selection.count <= BulkCleanup.explorerCapacity - remaining.reduce(0, { $0 + $1.remaining }),
              remaining.allSatisfy({ batch in batch.groups.allSatisfy { group in
                  group.items.allSatisfy { !selection.contains($0.url) }
              } }) else { throw SupportFile.Failure.stale }
        let plan = try selection.plan(using: scanner)
        let batch = try BulkCleanup(groups: CleanupRetry.trash(plan, results: nil), planned: selection.count)
        var next = self
        next.paused = [batch] + remaining
        guard try JSONEncoder().encode(next.paused).count <= SupportFile.limit / 2 else { throw SupportFile.Failure.tooLarge }
        try Task.checkCancellation()
        guard next.save(requireRoom: true) else { throw SupportFile.Failure.storage }
        return next
    }

    public func startBatch(source: String, planned: Int, bulk: BulkCleanup? = nil,
                           resuming: CleanupRetry? = nil) throws -> CleanupJournal {
        guard readable, pending == nil else { throw SupportFile.Failure.storage }
        if let bulk {
            let saved = remaining
            guard resuming == nil, bulk.valid(at: .now), bulk.planned <= planned,
                  saved.reduce(bulk.planned, { $0 + $1.remaining }) <= BulkCleanup.capacity,
                  try JSONEncoder().encode(saved + [bulk]).count < SupportFile.limit / 2
            else { throw SupportFile.Failure.tooLarge }
        }
        if let resuming {
            guard planned <= BulkCleanup.batchLimit, planned <= resuming.count, containsRemaining(resuming)
            else { throw SupportFile.Failure.stale }
        }
        if bulk != nil || resuming != nil {
            guard try file.read().stamp == stamp else { throw SupportFile.Failure.stale }
        }
        return try CleanupJournal(file: journal, source: source, planned: planned, bulk: bulk, continuing: resuming != nil)
    }

    public func containsRemaining(_ group: CleanupRetry) -> Bool {
        guard group.isUnattempted, group.count <= BulkCleanup.batchLimit else { return false }
        let ids = Set(group.items.map(\.id))
        return remaining.contains { $0.groups.contains { $0.id == group.id && ids.isSubset(of: $0.items.map(\.id)) } }
    }

    public func dismissingRemaining(_ id: UUID) async -> Self {
        var next = self
        next.paused = paused.compactMap { $0.dismissing(id) }
        if next.readable { next.save() }
        return next
    }

    private mutating func advance(_ batch: BulkCleanup?, entries: [ActivityRecord],
                                  review: InterruptedCleanup.Review? = nil, now: Date) {
        if let batch, batch.valid(at: now), !paused.contains(where: { $0.id == batch.id }) {
            paused.insert(batch, at: 0)
        }
        if let review {
            let ids = Set(retries.flatMap(\.items).filter { $0.url.path == review.path }.map(\.id))
            retries = retries.compactMap { $0.dismissing(ids) }
        }
        if let batch = paused.first(where: { $0.id == savedTasks?.batch }) {
            let paths = Set(batch.groups.flatMap { $0.items.map { $0.url.path } })
            for entry in entries where entry.kind == .trash && paths.contains(entry.detail ?? "") {
                if entry.failed { savedTasks?.blocked += 1 } else { savedTasks?.moved += 1 }
            }
            if let review, paths.contains(review.path), !entries.contains(where: { $0.detail == review.path }) {
                savedTasks?.uncertain += 1
            }
        }
        paused = paused.compactMap { $0.valid(at: now) ? $0.advancing(entries, pending: review) : nil }
    }

    private mutating func recover(now: Date, ignoring ignored: IgnoreList) {
        do {
            let (stamp, data) = try journal.read()
            guard let stamp else { return }
            pending = stamp
            guard let data else { throw SupportFile.Failure.storage }
            let (header, entries, move) = try CleanupJournal.decode(data)
            // A crash after archive replacement but before journal removal must not duplicate receipts.
            if header.id != lastBatch, now.timeIntervalSince(header.date) < Self.lifetime {
                var checked = entries
                for i in checked.indices { try checked[i].reopen(home: file.home) }
                guard Set(records.map(\.id)).isDisjoint(with: checked.map(\.id)) else { throw SupportFile.Failure.stale }
                let review = move.map { item in
                    let outcome = item.reconcile(home: file.home, ignoring: ignored, date: header.date, entries: &checked)
                    return InterruptedCleanup.Review(path: item.path, outcome: outcome)
                }
                if let deletion = header.deletion {
                    var summary = TrashInterruption(header: header, entries: checked, checkpoint: deletion)
                    summary.recheck(home: file.home, ignoring: ignored)
                    trashInterruptions.insert(summary, at: 0)
                } else {
                    interrupted = InterruptedCleanup(source: header.source, date: header.date,
                                                     planned: header.planned, recorded: checked.count, review: review)
                }
                lastBatch = header.id
                advance(header.bulk, entries: checked, review: review, now: now)
                insert(checked, now: now)
                guard save() else { return }
            }
            try journal.forget(stamp)
            pending = nil
        } catch {
            warning = "Couldn’t recover the last cleanup log. Check Trash and the original locations. Clear History to discard a damaged log."
        }
    }

    public func acknowledgingInterruption() async -> Self {
        var next = self
        next.interrupted = nil
        if next.readable { next.save() }
        return next
    }

    public func dismissingRetries(_ ids: Set<UUID>) async -> Self {
        var next = self
        next.retries = cleanupRetries.compactMap { $0.dismissing(ids) }
        if next.readable { next.save() }
        return next
    }

    public func adding(_ entries: [ActivityRecord], now: Date = .now, completing batch: CleanupJournal? = nil,
                       retries: [CleanupRetry] = [], step: UUID? = nil) async -> Self {
        var next = self
        if let step, let index = savedTasks?.steps.firstIndex(where: { $0.id == step && $0.state == .uncertain }),
           entries.count == 1, entries[0].kind == savedTasks?.steps[index].kind {
            next.savedTasks?.steps[index].state = entries[0].failed || entries[0].skipped ? .blocked : .completed
        }
        next.retries = retries + self.retries
        next.advance(batch?.header.bulk, entries: entries, now: now)
        next.insert(entries, now: now)
        if let batch {
            next.lastBatch = batch.header.id
            if let deletion = batch.deletion, deletion.stage != nil || entries.count < batch.header.planned {
                // In-session failures start uncertain. A user recheck supplies current exclusions.
                next.trashInterruptions.insert(TrashInterruption(header: batch.header, entries: entries,
                                                                 checkpoint: deletion), at: 0)
            }
        }
        if next.readable, next.save(), let batch {
            do { try batch.remove() }
            catch { next.warning = "The cleanup log could not be closed. Reopen TidyBeacon before starting another batch." }
        }
        return next
    }

    private mutating func insert(_ entries: [ActivityRecord], now: Date) {
        // Even when one cleanup exceeds the archive limit, show every result until the next operation.
        var recent = Array(entries.reversed())
        // Earlier archives have no grouping. Never guess which moves belonged together by timestamp.
        for index in recent.indices where recent[index].kind == .trash {
            recent[index].cleanupID = entries.first?.id
        }
        recent.append(contentsOf: records)
        records = Array(recent.lazy.filter { now.timeIntervalSince($0.date) < Self.lifetime }
            .prefix(max(Self.limit, entries.count)))
        retries = CleanupRetry.retained(retries, records: Array(records.prefix(Self.limit)), now: now)
    }

    public func recheckingTrash(ignoring ignored: IgnoreList) async -> Self {
        var next = self
        for index in next.trashInterruptions.indices {
            next.trashInterruptions[index].recheck(home: file.home, ignoring: ignored)
        }
        return next
    }

    public func returningToTrash(_ review: TrashInterruption, ignoring ignored: IgnoreList) async throws -> Self {
        func current() throws -> Bool { try file.read().stamp == stamp && journal.read().stamp == nil }
        guard readable, pending == nil, review.state == .stranded,
              let index = trashInterruptions.firstIndex(of: review), try current()
        else { throw TrashInterruption.Failure.changed }
        var next = self
        try next.trashInterruptions[index].returnToTrash(home: file.home, ignoring: ignored, stillCurrent: current)
        next.save()
        return next
    }

    public func recoverable(cleanupID: UUID?, ignoring ignored: IgnoreList) throws -> [ActivityRecord] {
        var seen = Set(records.compactMap(\.resolvedReceiptID))
        return try records.filter { record in
            try Task.checkCancellation()
            guard cleanupID == nil || cleanupID == record.cleanupID,
                  let file = record.recovery, seen.insert(file.id).inserted,
                  !file.isIgnored(by: ignored) else { return false }
            return file.canRestore
        }
    }

    @discardableResult private mutating func save(requireRoom: Bool = false) -> Bool {
        do {
            if itinerary == nil && records.isEmpty && interrupted == nil && paused.isEmpty && trashInterruptions.isEmpty {
                if let stamp { try file.forget(stamp) }
                stamp = nil
            } else {
                func encoded(_ queue: RetryQueue?, includePaused: Bool = true) throws -> Data {
                    try JSONEncoder().encode(Archive(version: 1, records: Array(records.prefix(Self.limit)),
                                                     lastBatch: lastBatch, interrupted: interrupted, retryQueue: queue,
                                                     remaining: paused.isEmpty || !includePaused ? nil : Remaining(paused),
                                                     itinerary: includePaused ? try itinerary.map { try JSONEncoder().encode($0) } : nil,
                                                     deletions: trashInterruptions.isEmpty ? nil : trashInterruptions))
                }
                let data = try encoded(retries.isEmpty ? nil : RetryQueue(retries))
                if data.count > SupportFile.limit {
                    if requireRoom { return false }
                    // Recovery receipts take priority over expiring review hints.
                    let reduced = try encoded(nil)
                    let keepPaused = reduced.count <= SupportFile.limit
                    stamp = try file.write(keepPaused ? reduced : encoded(nil, includePaused: false), replacing: stamp)
                    warning = keepPaused ? "Activity saved. Skipped items are available for this session only because history is full."
                        : "History is full. Remaining and skipped selections are available only until you quit."
                    return true
                }
                stamp = try file.write(data, replacing: stamp)
            }
            warning = records.count > Self.limit
                ? "Only the newest 10,000 entries were saved. Older results are visible until the next operation or quit."
                : nil
            return true
        } catch {
            warning = "Couldn’t save the latest history. Recent changes may be lost when you quit. Files in Trash remain available through Finder."
            return false
        }
    }

    public func cleared() async throws -> Self {
        guard readable || stamp != nil else { throw CocoaError(.fileWriteNoPermission) }
        guard try journal.read().stamp == pending else { throw SupportFile.Failure.stale }
        if let pending { try journal.forget(pending) }
        if let stamp { try file.forget(stamp) }
        return Self(file: file)
    }
}
