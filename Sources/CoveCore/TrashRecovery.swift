import Darwin
import Foundation

/// A session-only receipt for a single regular file moved into this account's home Trash.
public struct TrashRecovery: Identifiable, Sendable {
    public let id = UUID()
    public let original: URL
    public let trashed: URL
    private let parent: Stamp
    private let file: FileItem

    static func trash(_ url: URL) throws -> Self? {
        let bin = FileManager.default.homeDirectoryForCurrentUser.appending(path: ".Trash", directoryHint: .isDirectory)
        return try record(url, bin: bin) { source in
            var destination: NSURL?
            try FileManager.default.trashItem(at: source, resultingItemURL: &destination)
            return destination as URL?
        }
    }

    static func record(_ source: URL, bin: URL, move: (URL) throws -> URL?) throws -> Self? {
        let folder = source.deletingLastPathComponent()
        guard let directory = directoryInfo(folder), let before = metadata(source), FileItem.eligible(before) else {
            throw CocoaError(.fileReadNoPermission)
        }
        // Finder can rename a file in Trash. Never guess the name or report a failed move
        // just because the resulting file is inaccessible.
        guard let target = try move(source), target.isFileURL,
              target.deletingLastPathComponent().pathComponents == bin.pathComponents,
              let trash = directoryInfo(bin), trash.st_uid == getuid(), directory.st_uid == getuid(),
              let after = metadata(target), sameObject(Stamp(before), after),
              before.st_size == after.st_size, let item = FileItem(target, info: after) else { return nil }
        return Self(original: source, trashed: target, parent: Stamp(directory), file: item)
    }

    private static func sameObject(_ stamp: Stamp, _ current: stat) -> Bool {
        let now = Stamp(current)
        return stamp.device == now.device && stamp.inode == now.inode
            && stamp.birth == now.birth && stamp.birthNanos == now.birthNanos
    }

    public func restore() throws {
        func openFolder(_ url: URL) throws -> Int32 {
            let fd = url.deletingLastPathComponent().withUnsafeFileSystemRepresentation {
                $0.map { Darwin.open($0, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW_ANY) } ?? -1
            }
            guard fd >= 0 else { throw RecoveryError.changed }
            return fd
        }
        let from = try openFolder(trashed)
        defer { close(from) }
        let to = try openFolder(original)
        defer { close(to) }
        var dir = stat()
        var item = stat()
        let name = trashed.lastPathComponent
        guard fstat(from, &dir) == 0, dir.st_uid == getuid(),
              fstat(to, &dir) == 0, dir.st_uid == getuid(), Self.sameObject(parent, dir),
              fstatat(from, name, &item, AT_SYMLINK_NOFOLLOW) == 0, file.matches(item) else {
            throw RecoveryError.changed
        }
        // Both directories are pinned and the kernel refuses to overwrite any destination.
        guard renameatx_np(from, name, to, original.lastPathComponent, UInt32(RENAME_EXCL)) == 0 else {
            throw errno == EEXIST ? RecoveryError.occupied : RecoveryError.changed
        }
    }

    private enum RecoveryError: LocalizedError {
        case occupied, changed

        var errorDescription: String? {
            switch self {
            case .occupied: "Another item already uses that name. Nothing was replaced. Review both copies in Finder."
            case .changed: "The file or its original folder changed or is unavailable. Check Trash in Finder."
            }
        }
    }
}
