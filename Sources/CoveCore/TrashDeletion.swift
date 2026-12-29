import Darwin
import Foundation

/// Only unchanged, directly reviewed files qualify. A folder's measured size never authorizes deletion.
public struct TrashDeletion: Identifiable, Sendable {
    public let id = UUID()
    public let items: [TrashReport.Item]
    public let cleanupID: UUID?
    public var count: Int { items.count }
    public var bytes: Int64 { items.reduce(0) { $0 + $1.bytes } }

    public init?(report: TrashReport, selection: Set<URL>) {
        guard !selection.isEmpty else { return nil }
        let items = report.bins.flatMap(\.items).filter { selection.contains($0.id) }
        guard items.count == selection.count, Set(items.map(\.id)) == selection,
              items.allSatisfy(\.canDelete) else { return nil }
        if report.cleanupID != nil {
            guard items.allSatisfy({ $0.receipt?.isFolder == false }) else { return nil }
        }
        cleanupID = report.cleanupID
        self.items = items
    }

    public func conflicts(with ignored: IgnoreList) -> Bool {
        items.contains { item in
            ignored.overlaps(item.id) || item.previousLocations.contains { $0.isIgnored(by: ignored) }
        }
    }

    public func execute(ignoring ignored: IgnoreList, journal: CleanupJournal, shouldStop: @Sendable () -> Bool,
                        record: @Sendable (ActivityRecord) -> Void = { _ in },
                        progress: @Sendable (Int, String) -> Void) -> [ActivityRecord] {
        var results = [ActivityRecord]()
        guard count == journal.header.planned, !journal.resumable else { return [] }
        do { try journal.prepareDeletion(at: 0) }
        catch { return [] }
        let blocked = conflicts(with: ignored)
        var remaining = items[...]
        while let first = remaining.first, !shouldStop(), !Task.isCancelled {
            // One filesystem query per bin. A long argument list makes lsof recheck each path.
            let batch = remaining.prefix { $0.bin == first.bin }
            remaining.removeFirst(batch.count)
            let bulk = blocked ? nil : Self.bulkVolume(first)
            var busy: Result<Set<ino_t>, Error> = .success([])
            if let bulk, batch.contains(where: { $0.file?.isCurrent() == true }) {
                progress(results.count, "Checking file use in Trash…")
                busy = Result { try FileUseChecks.query(["+f", "--", bulk.mount], shouldStop: shouldStop, stopOnMatch: false) }
            }
            for item in batch {
                if journal.failed || shouldStop() || Task.isCancelled { return results }
                progress(results.count, "Checking and deleting selected files from Trash")
                let failure: String?
                var unresolved = false
                do {
                    guard !blocked else { throw Failure.ignored }
                    try Self.delete(item, journal: journal, index: results.count, flags: bulk?.flags ?? 0, busy: busy.get(), shouldStop: shouldStop)
                    failure = nil
                } catch is CancellationError { return results }
                catch FileUseFailure.cancelled { return results }
                catch let error as Failure {
                    failure = error.localizedDescription
                    if case .interrupted = error { unresolved = true }
                } catch { failure = error.localizedDescription }
                var result = ActivityRecord(.permanent, title: item.id.lastPathComponent, detail: item.id.path,
                                            bytes: item.bytes, failure: failure, receipt: item.receipt)
                if unresolved { result.unresolvedDeletion = true }
                journal.record(result)
                results.append(result)
                record(result)
                if unresolved || journal.failed { return results }
            }
        }
        return results
    }

    // Earlier kernels and other filesystems keep the individual open-file check.
    static func bulkVolume(_ item: TrashReport.Item) -> (mount: String, flags: Int32)? {
        #if compiler(>=6.2)
        if #available(macOS 26, *) {
            let bin = Darwin.open(item.id.deletingLastPathComponent().path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW_ANY)
            guard bin >= 0 else { return nil }
            defer { close(bin) }
            var root = stat(), mount = statfs()
            guard fstat(bin, &root) == 0, TrashRecovery.sameObject(item.bin, root), fstatfs(bin, &mount) == 0,
                  withUnsafeBytes(of: mount.f_fstypename, { $0.starts(with: "apfs\0".utf8) }) else { return nil }
            let path = withUnsafeBytes(of: mount.f_mntonname) { String(bytes: $0.prefix { $0 != 0 }, encoding: .utf8) }
            guard let path, path.hasPrefix("/"), let volume = directoryInfo(URL(filePath: path, directoryHint: .isDirectory)),
                  volume.st_dev == root.st_dev else { return nil }
            return (path, AT_NODELETEBUSY)
        }
        #endif
        return nil
    }

    private enum Failure: LocalizedError {
        case changed, ignored, unavailable, interrupted(String)

        var errorDescription: String? {
            switch self {
            case .changed: "The file changed, is in use or is no longer available. Rescan Trash."
            case .ignored: "The selection overlaps the Ignore List. Rescan Trash."
            case .unavailable: "Couldn’t safely delete this file. Check Trash in Finder."
            case .interrupted(let folder): "Deletion couldn’t be verified. Check Trash and the \(folder) folder in Finder before retrying."
            }
        }
    }

    private static func delete(_ item: TrashReport.Item, journal: CleanupJournal, index: Int, flags: Int32, busy: Set<ino_t>,
                               shouldStop: () -> Bool) throws {
        let parent = item.id.deletingLastPathComponent()
        let name = item.id.lastPathComponent
        guard let file = item.file, !name.hasPrefix("."), !name.contains("/"), !name.contains("\0"),
              let root = directoryInfo(parent), TrashRecovery.sameObject(item.bin, root),
              file.isCurrent(), !FileManager.default.isUbiquitousItem(at: item.id) else { throw Failure.changed }
        if flags == 0 { try FileUseChecks.requireIdle(item.id, regularFile: true, shouldStop: shouldStop) }
        guard !shouldStop(), !Task.isCancelled else { throw CancellationError() }
        let bin = Darwin.open(parent.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW_ANY)
        guard bin >= 0 else { throw Failure.changed }
        defer { close(bin) }
        var dir = stat(), before = stat()
        guard fstat(bin, &dir) == 0, TrashRecovery.sameObject(item.bin, dir),
              dir.st_uid == getuid(), dir.st_mode & 0o022 == 0,
              fstatat(bin, name, &before, AT_SYMLINK_NOFOLLOW) == 0, file.matches(before),
              !busy.contains(before.st_ino),
              flags == 0 || faccessat(bin, name, R_OK, AT_EACCESS | AT_SYMLINK_NOFOLLOW) == 0 else {
            throw Failure.changed
        }
        // An event-only descriptor pins identity without counting as an open reader at unlink.
        let mode = flags == 0 ? O_RDONLY : O_EVTONLY
        let fd = openat(bin, name, mode | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC | O_EXLOCK)
        guard fd >= 0 else { throw Failure.changed }
        defer { close(fd) }
        guard fstat(fd, &before) == 0, file.matches(before), before.st_blocks == item.bytes / 512 else {
            throw Failure.changed
        }

        // unlinkat can't match an inode. Isolate the name first, then compare it to the open file.
        // If interrupted, the original filename remains inside a visible folder in this same Trash.
        let token = UUID()
        let folder = TrashStage.folder(token)
        guard mkdirat(bin, folder, 0o700) == 0 else { throw Failure.unavailable }
        let staging = openat(bin, folder, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
        guard staging >= 0 else { throw Failure.unavailable }
        defer { close(staging) }
        var staged = stat()
        guard fstat(staging, &staged) == 0, staged.st_dev == dir.st_dev, staged.st_uid == getuid() else {
            throw Failure.unavailable
        }
        func stillPrivate() -> Bool {
            var current = stat()
            return fstatat(bin, folder, &current, AT_SYMLINK_NOFOLLOW) == 0 &&
                TrashRecovery.sameObject(Stamp(staged), current) && current.st_uid == getuid() &&
                current.st_mode & S_IFMT == S_IFDIR && current.st_mode & 0o7777 == 0o700
        }
        defer {
            var current = stat()
            if fstatat(bin, folder, &current, AT_SYMLINK_NOFOLLOW) == 0,
               TrashRecovery.sameObject(Stamp(staged), current) {
                _ = unlinkat(bin, folder, AT_REMOVEDIR)
            }
        }
        guard !shouldStop(), !Task.isCancelled else { throw CancellationError() }
        guard stillPrivate() else { throw Failure.unavailable }
        let receipt = TrashStage(item: item, before: before, token: token, staging: staged)
        try journal.prepareDeletion(receipt, at: index)
        guard !shouldStop(), !Task.isCancelled else { throw CancellationError() }
        var target = stat(), held = stat()
        guard stillPrivate(),
              let currentParent = directoryInfo(parent), TrashRecovery.sameObject(item.bin, currentParent),
              fstatat(bin, name, &target, AT_SYMLINK_NOFOLLOW) == 0, file.matches(target),
              renameatx_np(bin, name, staging, name, UInt32(RENAME_EXCL)) == 0 else { throw Failure.changed }

        guard let liveParent = directoryInfo(parent), TrashRecovery.sameObject(item.bin, liveParent),
              fstat(fd, &held) == 0, FileItem.eligible(held), held.st_size == before.st_size,
              held.st_mode == before.st_mode, held.st_flags == before.st_flags,
              held.st_mtimespec.tv_sec == before.st_mtimespec.tv_sec,
              held.st_mtimespec.tv_nsec == before.st_mtimespec.tv_nsec,
              stillPrivate(), fstatat(staging, name, &target, AT_SYMLINK_NOFOLLOW) == 0,
              FileItem.eligible(target), Stamp(target) == Stamp(held), target.st_blocks == before.st_blocks,
              unlinkat(staging, name, flags) == 0 else {
            // Never overwrite a replacement or leave a newly swapped item unreported.
            guard stillPrivate(), let parentNow = directoryInfo(parent), TrashRecovery.sameObject(item.bin, parentNow),
                  fstatat(staging, name, &target, AT_SYMLINK_NOFOLLOW) == 0,
                  TrashRecovery.sameObject(Stamp(before), target),
                  renameatx_np(staging, name, bin, name, UInt32(RENAME_EXCL)) == 0 else {
                throw Failure.interrupted(folder)
            }
            throw Failure.unavailable
        }
        guard fstat(fd, &held) == 0, held.st_nlink == 0 else { throw Failure.interrupted(folder) }
    }
}
