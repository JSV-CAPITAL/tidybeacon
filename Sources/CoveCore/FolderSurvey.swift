import CryptoKit
import Foundation

/// A walk spanning helper checks can only suggest a contributor. Never use it as a disk endpoint.
struct FolderSurvey: Codable, Sendable {
    struct Reading: Codable, Sendable {
        let started: Date
        let ended: Date
        let bytes: Int64
    }

    struct Batch: Codable, Sendable {
        let started: Date
        let entries: Int
        let bytes: Int64
        let linked: Bool
        let positions: [WatchBatch.Position]
    }

    let rules: Data
    var batch: Batch?
    var latest: Reading?
    var previous: Reading?
    var oldest: Date? { previous?.started ?? latest?.started ?? batch?.started }

    func retained(at now: Date) -> Self? {
        var result = self
        func expired(_ date: Date) -> Bool { !(0..<604_800).contains(now.timeIntervalSince(date)) }
        if let batch, expired(batch.started) { result.batch = nil }
        if let latest, expired(latest.started) { result.latest = nil }
        if let previous, expired(previous.started) { result.previous = nil }
        return result.oldest == nil ? nil : result
    }

    func valid(at date: Date, root: Stamp) -> Bool {
        guard oldest != nil, rules.count == 32, previous == nil || latest != nil else { return false }
        var bound = date
        if let batch {
            guard batch.started <= date, (1...1_000_000_000).contains(batch.entries), batch.bytes >= 0,
                  (1...80).contains(batch.positions.count), let first = batch.positions.first,
                  first.directory.inode == root.inode, first.directory.birth == root.birth,
                  first.directory.birthNanos == root.birthNanos else { return false }
            var budget = min(batch.entries, Pass.replayLimit)
            for (i, position) in batch.positions.enumerated() {
                guard position.directory.device == root.device, !position.moved, position.prefix.count == 32,
                      position.count >= 0, position.count <= budget,
                      position.count > 0 || i == batch.positions.count - 1 else { return false }
                budget -= position.count
            }
            bound = batch.started
        }
        for reading in [latest, previous].compactMap({ $0 }) {
            guard reading.bytes >= 0, reading.started < reading.ended, reading.ended <= bound else { return false }
            bound = reading.started
        }
        return true
    }

    /// Directory seek cookies expire on close. Verify the active directory chain and its
    /// name prefixes on reopen. Do not save names or repeat file measurements during replay.
    final class Frame {
        private let directory: Stamp
        private let saved: WatchBatch.Position?
        private var hash = SHA256()
        private var count = 0
        let reopensChild: Bool
        var replaying: Bool { count < (saved?.count ?? 0) }

        init(_ directory: Stamp, saved: WatchBatch.Position?, reopensChild: Bool) throws {
            self.directory = directory
            self.saved = saved
            self.reopensChild = reopensChild
            if let saved, saved.directory != directory || (saved.count == 0 && saved.prefix != position.prefix) {
                throw SpaceInventory.CoverageIssue.changed
            }
        }

        func record(_ name: String) throws {
            hash.update(data: name.utf8CString.withUnsafeBytes { Data($0) })
            count += 1
            if let saved, saved.count == count, saved.prefix != position.prefix {
                throw SpaceInventory.CoverageIssue.changed
            }
        }

        var position: WatchBatch.Position {
            .init(directory: directory, moved: false, count: count, prefix: Data(hash.finalize()))
        }
    }

    final class Pass {
        // Bound extra name reads as well as the four-second deadline, including very wide folders.
        static let replayLimit = 1_000_000
        private let prior: Batch?
        private let now: Date
        private var stack = [Frame]()
        private var restoring: ArraySlice<WatchBatch.Position>
        private var bytes: Int64
        private(set) var survey: FolderSurvey
        var resumed: Bool { prior != nil }
        var linked: Bool { prior?.linked == true }
        var advanced: Bool { (survey.batch?.entries ?? 0) > (prior?.entries ?? 0) }

        init(_ previous: FolderSurvey?, rules: Data, now: Date) {
            var current = previous?.rules == rules ? previous?.retained(at: now) : nil
            prior = current?.batch
            current?.batch = nil
            survey = current ?? FolderSurvey(rules: rules)
            self.now = now
            bytes = prior?.bytes ?? 0
            restoring = (prior?.positions ?? [])[...]
        }

        func enter(_ directory: Stamp) throws -> Frame {
            let saved = restoring.popFirst()
            let frame = try Frame(directory, saved: saved, reopensChild: !restoring.isEmpty)
            stack.append(frame)
            return frame
        }

        func leave() { stack.removeLast() }

        func add(_ allocated: Int64) throws {
            guard allocated <= Int64.max - bytes else { throw SpaceInventory.CoverageIssue.unsupported }
            bytes += allocated
        }

        func pause(entries: Int, linked: Bool) {
            // A timeout during prefix validation has not invalidated the previous position.
            guard entries > 0 else { survey.batch = prior; return }
            guard restoring.isEmpty, !stack.contains(where: { $0.replaying }) else { return }
            let positions = stack.map(\.position)
            let total = (prior?.entries ?? 0) + entries
            guard total <= 1_000_000_000, positions.reduce(0, { $0 + $1.count }) <= Self.replayLimit else { return }
            survey.batch = Batch(started: prior?.started ?? now, entries: total, bytes: bytes,
                                 linked: linked || self.linked, positions: positions)
        }

        func finish() throws {
            guard let prior, restoring.isEmpty, prior.started < now else { throw SpaceInventory.CoverageIssue.changed }
            survey.previous = survey.latest
            survey.latest = Reading(started: prior.started, ended: now, bytes: bytes)
        }
    }
}
