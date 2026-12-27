import Darwin
import Foundation

/// Only unchanged, directly reviewed files qualify. A folder's measured size never authorizes deletion.
public struct TrashDeletion: Identifiable, Sendable {
    public let id = UUID()
    public let items: [TrashReport.Item]
    public var count: Int { items.count }
    public var bytes: Int64 { items.reduce(0) { $0 + $1.bytes } }

    public init?(report: TrashReport, selection: Set<URL>) {
        guard !selection.isEmpty else { return nil }
        let items = report.bins.flatMap(\.items).filter { selection.contains($0.id) }
        guard items.count == selection.count, Set(items.map(\.id)) == selection,
              items.allSatisfy(\.canDelete) else { return nil }
        self.items = items
    }

    public func conflicts(with ignored: IgnoreList) -> Bool {
        items.contains { item in
            ignored.overlaps(item.id) || item.previousLocations.contains { $0.isIgnored(by: ignored) }
        }
    }

    public func execute(ignoring ignored: IgnoreList, shouldStop: @Sendable () -> Bool,
                        progress: @Sendable (Int, String) -> Void) -> [ActivityRecord] {
        var results = [ActivityRecord]()
        let blocked = conflicts(with: ignored)
        for item in items {
            if shouldStop() || Task.isCancelled { break }
            progress(results.count, "Checking and deleting selected files from Trash")
            let failure: String?
            var detail = item.id.path
            do {
                guard !blocked else { throw Failure.ignored }
                try Self.delete(item)
                failure = nil
            } catch let error as Failure {
                failure = error.localizedDescription
                // Activity persists detail, but discards generic diagnostic strings on relaunch.
                if case .interrupted = error { detail += "\n" + error.localizedDescription }
            } catch { failure = error.localizedDescription }
            results.append(ActivityRecord(.permanent, title: item.id.lastPathComponent, detail: detail,
                                          bytes: item.bytes, failure: failure))
        }
        return results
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

    private static func delete(_ item: TrashReport.Item) throws {
        let parent = item.id.deletingLastPathComponent()
        let name = item.id.lastPathComponent
        guard let file = item.file, !name.hasPrefix("."), !name.contains("/"), !name.contains("\0"),
              let root = directoryInfo(parent), TrashRecovery.sameObject(item.bin, root),
              file.isCurrent(), !FileManager.default.isUbiquitousItem(at: item.id),
              directoryIsIdle(item.id, regularFile: true) else { throw Failure.changed }
        let bin = Darwin.open(parent.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW_ANY)
        guard bin >= 0 else { throw Failure.changed }
        defer { close(bin) }
        var dir = stat(), before = stat()
        guard fstat(bin, &dir) == 0, TrashRecovery.sameObject(item.bin, dir),
              dir.st_uid == getuid(), dir.st_mode & 0o022 == 0,
              fstatat(bin, name, &before, AT_SYMLINK_NOFOLLOW) == 0, file.matches(before) else { throw Failure.changed }
        let fd = openat(bin, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC | O_EXLOCK)
        guard fd >= 0 else { throw Failure.changed }
        defer { close(fd) }
        guard fstat(fd, &before) == 0, file.matches(before), before.st_blocks == item.bytes / 512 else {
            throw Failure.changed
        }

        // unlinkat can't match an inode. Isolate the name first, then compare it to the open file.
        // If interrupted, the original filename remains inside a visible folder in this same Trash.
        let folder = "DiskCove Review \(UUID().uuidString)"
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
        try Task.checkCancellation()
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
              unlinkat(staging, name, 0) == 0 else {
            // Never overwrite a replacement or leave a newly swapped item unreported.
            guard fstatat(staging, name, &target, AT_SYMLINK_NOFOLLOW) == 0,
                  TrashRecovery.sameObject(Stamp(before), target),
                  renameatx_np(staging, name, bin, name, UInt32(RENAME_EXCL)) == 0 else {
                throw Failure.interrupted(folder)
            }
            throw Failure.unavailable
        }
        guard fstat(fd, &held) == 0, held.st_nlink == 0 else { throw Failure.interrupted(folder) }
    }
}
