import Darwin
import Foundation

/// The original free-space reading stays attached to one cleanup, including subsequent Trash reviews.
public struct CleanupSession: Sendable {
    public let id: UUID
    public let goal: Int64?
    public let before: StorageTrend.Point?
    public private(set) var after: StorageTrend.Point?
    public var change: Int64? { CleanupOutcome.change(before: before, after: after) }

    public init?(results: [ActivityRecord], goal: Int64?, before: StorageTrend.Point?, after: StorageTrend.Point?) {
        // ActivityHistory assigns the first operation's ID to every move in its batch.
        guard let id = results.first?.id, results.contains(where: { $0.kind == .trash && !$0.failed }) else { return nil }
        self.id = id
        self.goal = goal
        self.before = before
        self.after = after
    }

    /// Undo can come from Activity or Recovery Center, including a selection across several cleanups.
    public func covers(_ selection: [TrashRecovery], in history: ActivityHistory?) -> Bool {
        guard let history, !selection.isEmpty else { return false }
        let receipts = Set(history.outstandingMoves(in: id).compactMap { $0.recovery?.id })
        return receipts.isSuperset(of: selection.map(\.id))
    }

    public mutating func measure(_ reading: StorageTrend.Point?) { after = reading }
}

extension ActivityHistory {
    public func outstandingMoves(in cleanupID: UUID) -> [ActivityRecord] {
        let resolved = Set(records.compactMap(\.resolvedReceiptID))
        return records.filter { record in
            guard record.cleanupID == cleanupID, record.kind == .trash, !record.failed else { return false }
            return record.recovery.map { !resolved.contains($0.id) } ?? true
        }
    }
}

/// Verified allocations still occupying the home volume. None are free space.
public struct HeldInTrash: Sendable {
    public let sinceStart: Int64
    public let earlier: Int64
    public let skipped: Int
    public var hasReceipts: Bool { sinceStart > 0 || earlier > 0 }
}

extension TrashInventory {
    /// Look up only names from the requested cleanup. Never walk other Trash entries or other volumes.
    public func scan(cleanupID: UUID, history: ActivityHistory, ignoring rules: IgnoreList = .init()) throws -> TrashReport {
        let rows = history.outstandingMoves(in: cleanupID)
        let bin = try receiptBin(rows, history: history, ignoring: rules)
        return TrashReport(bins: [bin], cleanupID: cleanupID, incompleteVolumes: false)
    }

    public func heldInTrash(since start: Date, history: ActivityHistory, ignoring rules: IgnoreList) throws -> HeldInTrash? {
        let resolved = Set(history.records.compactMap(\.resolvedReceiptID))
        let moves = history.records.filter {
            guard let receipt = $0.recovery, !resolved.contains(receipt.id) else { return false }
            return $0.cleanupID != nil && $0.kind == .trash && !$0.failed
        }
        let bin = try receiptBin(moves, history: history, ignoring: rules, checkingRestore: false)
        guard !bin.unavailable else { return nil }
        let recent = Set(moves.lazy.filter { $0.date >= start }.compactMap { $0.recovery?.id })
        var sinceStart: Int64 = 0, earlier: Int64 = 0
        for item in bin.items {
            guard let id = item.receipt?.id, item.bytes >= 0,
                  item.bytes <= Int64.max - sinceStart - earlier else { return nil }
            if recent.contains(id) { sinceStart += item.bytes } else { earlier += item.bytes }
        }
        return HeldInTrash(sinceStart: sinceStart, earlier: earlier, skipped: bin.skipped)
    }

    /// Trigger at most on verified, day-old receipts. Missing metadata never contributes to an estimate.
    public func reminderBytes(history: ActivityHistory, ignoring rules: IgnoreList, now: Date = .now) throws -> Int64? {
        guard let amount = try pastCleanupBytes(history: history, ignoring: rules, now: now),
              amount >= 1_000_000_000 else { return nil }
        return amount
    }

    func pastCleanupBytes(history: ActivityHistory, ignoring rules: IgnoreList, now: Date) throws -> Int64? {
        let resolved = Set(history.records.compactMap(\.resolvedReceiptID))
        let older = history.records.filter {
            guard let receipt = $0.recovery, $0.cleanupID != nil, !resolved.contains(receipt.id) else { return false }
            let age = now.timeIntervalSince($0.date)
            return age >= 86_400 && age < 30 * 86_400
        }
        guard !older.isEmpty else { return nil }
        let bin = try receiptBin(older, history: history, ignoring: rules, checkingRestore: false)
        guard !bin.unavailable, !bin.items.isEmpty else { return nil }
        return bin.bytes
    }

    private func receiptBin(_ rows: [ActivityRecord], history: ActivityHistory, ignoring rules: IgnoreList,
                            checkingRestore: Bool = true) throws -> TrashReport.Bin {
        try Task.checkCancellation()
        let root = home.appending(path: ".Trash", directoryHint: .isDirectory)
        var bin = TrashReport.Bin(id: root, name: "Verified in Trash")
        guard !rows.isEmpty else { return bin }
        guard !rules.contains(root) else { bin.skipped = rows.count; return bin }
        let fd = Darwin.open(root.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW_ANY)
        guard fd >= 0 else { bin.unavailable = true; return bin }
        defer { close(fd) }
        var parent = stat()
        guard fstat(fd, &parent) == 0, parent.st_uid == getuid(), parent.st_mode & 0o022 == 0,
              directoryInfo(home)?.st_dev == parent.st_dev,
              (try? root.resourceValues(forKeys: [.volumeIsLocalKey]))?.volumeIsLocal == true else {
            bin.unavailable = true
            return bin
        }
        let receipts = ReceiptIndex(history)
        var seen = Set<Stamp>()
        for row in rows {
            try Task.checkCancellation()
            var info = stat()
            guard let receipt = row.recovery, !receipt.isIgnored(by: rules),
                  receipt.trashed.deletingLastPathComponent().pathComponents == root.pathComponents,
                  receipt.trashed.lastPathComponent == receipt.ticket.name,
                  !receipt.ticket.name.hasPrefix("."), !receipt.ticket.name.contains("/"),
                  receipt.trashed.path.rangeOfCharacter(from: .controlCharacters) == nil,
                  fstatat(fd, receipt.ticket.name, &info, AT_SYMLINK_NOFOLLOW) == 0,
                  info.st_dev == parent.st_dev, info.st_uid == getuid(), Stamp(info) == receipt.ticket.file,
                  info.st_size == receipt.ticket.size, seen.insert(receipt.ticket.file).inserted,
                  !FileManager.default.isUbiquitousItem(at: receipt.trashed)
            else { bin.skipped += 1; continue }
            let prior = receipts.previousLocations(receipt.trashed, info)
            guard !prior.contains(where: { $0.isIgnored(by: rules) }) else { bin.skipped += 1; continue }
            let bytes: Int64
            let file: FileItem?
            if receipt.isAppBundle {
                guard info.st_mode & S_IFMT == S_IFDIR, let snapshot = try? ToolItem.appSnapshot(receipt.trashed),
                      snapshot.tree == receipt.ticket.tree else { bin.skipped += 1; continue }
                bytes = snapshot.bytes
                file = nil
            } else if receipt.isFolder {
                guard info.st_mode & S_IFMT == S_IFDIR, let item = try? ToolItem.capture(receipt.trashed, label: ""),
                      item.recoveryTree == receipt.ticket.tree, let size = item.bytes else { bin.skipped += 1; continue }
                bytes = size
                file = nil
            } else {
                guard let verified = FileItem(receipt.trashed, info: info) else { bin.skipped += 1; continue }
                bytes = verified.allocated
                file = receipt.application == nil && info.st_mode & 0o111 == 0 ? verified : nil
            }
            let modified = Date(timeIntervalSince1970: Double(info.st_mtimespec.tv_sec) + Double(info.st_mtimespec.tv_nsec) / 1e9)
            bin.items.append(.init(id: receipt.trashed, folder: receipt.isFolder, bytes: bytes, modified: modified,
                                   receipt: receipt, canRestore: checkingRestore && receipt.canRestore,
                                   previousLocations: prior, bin: Stamp(parent), file: file))
        }
        try Task.checkCancellation()
        guard let current = directoryInfo(root), TrashRecovery.sameObject(Stamp(parent), current) else {
            throw CocoaError(.fileReadUnknown)
        }
        bin.items.sort { $0.bytes > $1.bytes }
        return bin
    }
}
