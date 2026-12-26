import Darwin
import Foundation

/// A receipt for a single regular file moved into this account's home Trash.
public struct TrashRecovery: Identifiable, Sendable {
    struct Ticket: Codable, Sendable {
        let id: UUID
        let name: String
        let parent: Stamp
        let file: Stamp
        let size: Int64
    }

    public var id: UUID { ticket.id }
    public let original: URL
    public let trashed: URL
    let ticket: Ticket

    // A saved record can only name a direct child of this account's Trash.
    static func reopen(_ ticket: Ticket, path: String, home: URL) -> Self? {
        func safe(_ name: String) -> Bool {
            !name.isEmpty && !name.hasPrefix(".") && !name.contains("/") && !name.contains("\0")
        }
        guard safe(ticket.name), ticket.size > 0, path.hasPrefix(home.path + "/") else { return nil }
        let parts = path.dropFirst(home.path.count + 1).split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard parts.count >= 2, parts.allSatisfy(safe),
              !parts.dropLast().contains(where: { ["applications", "node_modules", "deriveddata", "vendor"].contains($0.lowercased()) })
        else { return nil }
        if parts[0].lowercased() == "library" {
            let mail = ["Library", "Containers", "com.apple.mail", "Data", "Library", "Mail Downloads"]
            let attachment = parts.starts(with: mail) && parts.count == mail.count + 2
                && UUID(uuidString: parts[mail.count]) != nil
            guard attachment || (parts.count >= 3 && ["Caches", "Logs"].contains(parts[1])) else { return nil }
        }
        let target = home.appending(path: ".Trash", directoryHint: .isDirectory)
            .appending(component: ticket.name, directoryHint: .notDirectory)
        return Self(original: URL(filePath: path, directoryHint: .notDirectory), trashed: target, ticket: ticket)
    }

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
              before.st_size == after.st_size, FileItem.eligible(after) else { return nil }
        let ticket = Ticket(id: UUID(), name: target.lastPathComponent, parent: Stamp(directory),
                            file: Stamp(after), size: after.st_size)
        return Self(original: source, trashed: target, ticket: ticket)
    }

    private static func sameObject(_ stamp: Stamp, _ current: stat) -> Bool {
        let now = Stamp(current)
        return stamp.device == now.device && stamp.inode == now.inode
            && stamp.birth == now.birth && stamp.birthNanos == now.birthNanos
    }

    var canRestore: Bool { (try? checkAndRestore(move: false)) != nil }
    public func isAvailable() async -> Bool { canRestore }

    public func restore() throws { try checkAndRestore(move: true) }

    public func isIgnored(by ignored: IgnoreList) -> Bool {
        ignored.overlaps(original) || ignored.overlaps(trashed)
    }

    public static func restore(_ files: [Self], ignoring ignored: IgnoreList) -> [ActivityRecord] {
        files.map { file in
            let failure: String?
            do {
                try Task.checkCancellation()
                guard !file.isIgnored(by: ignored) else { throw RecoveryError.ignored }
                try file.restore()
                failure = nil
            } catch { failure = error.localizedDescription }
            return ActivityRecord(.restore, title: file.original.lastPathComponent, failure: failure, receipt: file)
        }
    }

    private func checkAndRestore(move: Bool) throws {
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
              fstat(to, &dir) == 0, dir.st_uid == getuid(), Self.sameObject(ticket.parent, dir),
              fstatat(from, name, &item, AT_SYMLINK_NOFOLLOW) == 0, FileItem.eligible(item),
              Stamp(item) == ticket.file, item.st_size == ticket.size else {
            throw RecoveryError.changed
        }
        guard move else {
            guard fstatat(to, original.lastPathComponent, &item, AT_SYMLINK_NOFOLLOW) != 0, errno == ENOENT
            else { throw RecoveryError.occupied }
            return
        }
        // Both directories are pinned and the kernel refuses to overwrite any destination.
        guard renameatx_np(from, name, to, original.lastPathComponent, UInt32(RENAME_EXCL)) == 0 else {
            throw errno == EEXIST ? RecoveryError.occupied : RecoveryError.changed
        }
    }

    private enum RecoveryError: LocalizedError {
        case occupied, changed, ignored

        var errorDescription: String? {
            switch self {
            case .ignored: "The file or its location is on the Ignore List."
            case .occupied: "Another item already uses that name. Nothing was replaced. Review both copies in Finder."
            case .changed: "The file or its original folder changed or is unavailable. Check Trash in Finder."
            }
        }
    }
}
