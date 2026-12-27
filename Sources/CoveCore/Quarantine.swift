import Darwin
import Foundation

/// User-confirmed containment of a detected, single file directly in Downloads.
public struct Quarantine: Sendable {
    public struct Entry: Identifiable, Sendable {
        fileprivate let record: Record
        public var id: UUID { record.id }
        public var threat: String { record.threat }
        public var date: Date { record.date }
        public var size: Int64 { record.size }
        public let original: URL
        public let issue: String?
    }

    fileprivate struct Record: Codable, Equatable, Sendable {
        let id: UUID
        let name: String
        let threat: String
        let date: Date
        let size: Int64
        let parent: Stamp
        var stored: Stamp?
    }

    private enum Failure: LocalizedError {
        case unavailable, changed, occupied, checkVault, checkDownloads

        var errorDescription: String? {
            switch self {
            case .unavailable: "Quarantine storage is unavailable. Check access to TidyBeacon’s Application Support folder."
            case .changed: "The file or its location changed, is busy or is protected. Review the file again."
            case .occupied: "The original name is in use. Nothing was replaced."
            case .checkVault: "The move may have completed. Review TidyBeacon’s Quarantine folder before retrying."
            case .checkDownloads: "Check Downloads. TidyBeacon couldn’t confirm the restored file and update its receipt."
            }
        }
    }

    private static let changes = NSLock()
    private let downloads: URL
    private let vault: URL
    private let index: SupportFile
    private let idle: @Sendable (URL) -> Bool

    public init(home: URL = FileManager.default.homeDirectoryForCurrentUser) {
        self.init(home: home, idle: { directoryIsIdle($0, regularFile: true) })
    }

    init(home: URL, idle: @escaping @Sendable (URL) -> Bool) {
        downloads = home.appending(path: "Downloads", directoryHint: .isDirectory)
        vault = home.appending(path: "Library/Application Support/DiskCove/Quarantine", directoryHint: .isDirectory)
        index = SupportFile(home: home, filename: "Quarantine.json")
        self.idle = idle
    }

    private func original(_ name: String) -> URL? {
        guard !name.isEmpty, !name.hasPrefix("."), !name.contains("/"),
              name.rangeOfCharacter(from: .controlCharacters) == nil,
              !["key", "pem", "p12", "pfx", "keychain", "keychain-db", "kdbx", "env", "mobileprovision"]
                .contains((name as NSString).pathExtension.lowercased()),
              !["id_rsa", "id_ed25519", "credentials", "passwords"].contains(where: name.lowercased().hasPrefix)
        else { return nil }
        return downloads.appending(component: name, directoryHint: .notDirectory)
    }

    private func localDownloads() -> stat? {
        guard let info = directoryInfo(downloads), info.st_uid == getuid(), info.st_mode & 0o022 == 0,
              info.st_flags & UInt32(SF_DATALESS | UF_HIDDEN) == 0,
              directoryInfo(index.home)?.st_dev == info.st_dev,
              (try? downloads.resourceValues(forKeys: [.volumeIsLocalKey]))?.volumeIsLocal == true,
              !FileManager.default.isUbiquitousItem(at: downloads),
              metadata(downloads.appending(path: ".git")) == nil, errno == ENOENT else { return nil }
        return info
    }

    public func canIsolate(_ file: FileItem, ignoring ignored: IgnoreList) -> Bool {
        guard original(file.url.lastPathComponent) == file.url,
              !ignored.overlaps(file.url), !ignored.overlaps(vault),
              let parent = localDownloads(), let info = metadata(file.url),
              info.st_dev == parent.st_dev, file.matches(info), info.st_mode & 0o7022 == 0,
              !FileManager.default.isUbiquitousItem(at: file.url)
        else { return false }
        return Downloads.isComplete(file)
    }

    private func records() throws -> (Stamp?, [Record]) {
        let (stamp, data) = try index.read()
        guard stamp != nil else { return (nil, []) }
        guard let data, let records = try? JSONDecoder().decode([Record].self, from: data),
              Set(records.map(\.id)).count == records.count,
              records.allSatisfy({ original($0.name) != nil && $0.size > 0 }) else { throw Failure.unavailable }
        return (stamp, records)
    }

    private func openVault(create: Bool) throws -> Int32 {
        let parent = Darwin.open(vault.deletingLastPathComponent().path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW_ANY)
        guard parent >= 0 else { throw Failure.unavailable }
        defer { close(parent) }
        var info = stat()
        guard fstat(parent, &info) == 0, info.st_uid == getuid(), info.st_mode & 0o022 == 0,
              info.st_dev == directoryInfo(index.home)?.st_dev else { throw Failure.unavailable }
        if create, mkdirat(parent, "Quarantine", 0o700) != 0, errno != EEXIST { throw Failure.unavailable }
        let fd = openat(parent, "Quarantine", O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
        guard fd >= 0 else { throw Failure.unavailable }
        guard fstat(fd, &info) == 0, info.st_uid == getuid(), info.st_mode & 0o7777 == 0o700,
              info.st_dev == directoryInfo(index.home)?.st_dev else {
            close(fd)
            throw Failure.unavailable
        }
        return fd
    }

    private func verified(_ record: Record, in fd: Int32) -> Bool {
        var item = stat()
        return fstatat(fd, record.id.uuidString, &item, AT_SYMLINK_NOFOLLOW) == 0
            && FileItem.eligible(item) && item.st_mode & 0o7777 == 0o600
            && item.st_size == record.size && Stamp(item) == record.stored
    }

    public func entries() throws -> [Entry] {
        let (_, records) = try records()
        guard !records.isEmpty else { return [] }
        let fd = try openVault(create: false)
        defer { close(fd) }
        return try records.reversed().map { record in
            guard let url = original(record.name) else { throw Failure.unavailable }
            let issue = verified(record, in: fd) ? nil : "Interrupted move or changed file. Check Quarantine and Downloads."
            return Entry(record: record, original: url, issue: issue)
        }
    }

    public func isolate(_ file: FileItem, threat: String, ignoring ignored: IgnoreList) throws -> Entry {
        try Task.checkCancellation()
        guard !threat.isEmpty, threat.utf8.count <= 512, threat.rangeOfCharacter(from: .controlCharacters) == nil,
              canIsolate(file, ignoring: ignored), idle(file.url) else { throw Failure.changed }
        guard Self.changes.try() else { throw Failure.changed }
        defer { Self.changes.unlock() }
        let source = Darwin.open(downloads.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW_ANY)
        guard source >= 0 else { throw Failure.changed }
        defer { close(source) }
        let name = file.url.lastPathComponent
        let fd = openat(source, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC | O_EXLOCK)
        guard fd >= 0 else { throw Failure.changed }
        defer { close(fd) }
        var dir = stat(), before = stat()
        guard fstat(source, &dir) == 0, fstat(fd, &before) == 0, file.matches(before) else { throw Failure.changed }
        let (stamp, old) = try records()
        var record = Record(id: UUID(), name: name, threat: threat, date: .now, size: file.size, parent: Stamp(dir))
        // Write the destination and original name before moving anything. An interrupted move stays visible.
        let pending = try index.write(JSONEncoder().encode(old + [record]), replacing: stamp)
        var moved = false
        defer {
            if !moved { _ = try? index.write(JSONEncoder().encode(old), replacing: pending) }
        }
        let dest = try openVault(create: true)
        defer { close(dest) }
        var current = stat(), movedFile = stat()
        try Task.checkCancellation()
        guard canIsolate(file, ignoring: ignored),
              fstatat(source, name, &current, AT_SYMLINK_NOFOLLOW) == 0, file.matches(current),
              renameatx_np(source, name, dest, record.id.uuidString, UInt32(RENAME_EXCL)) == 0 else { throw Failure.changed }
        moved = true
        guard fstat(fd, &current) == 0, FileItem.eligible(current),
              fstatat(dest, record.id.uuidString, &movedFile, AT_SYMLINK_NOFOLLOW) == 0, Stamp(movedFile) == Stamp(current),
              current.st_size == before.st_size, current.st_mtimespec.tv_sec == before.st_mtimespec.tv_sec,
              current.st_mtimespec.tv_nsec == before.st_mtimespec.tv_nsec,
              fchmod(fd, 0o600) == 0, fstat(fd, &current) == 0 else { throw Failure.checkVault }
        record.stored = Stamp(current)
        guard verified(record, in: dest),
              (try? index.write(JSONEncoder().encode(old + [record]), replacing: pending)) != nil
        else { throw Failure.checkVault }
        return Entry(record: record, original: file.url, issue: nil)
    }

    public func restore(_ entry: Entry, ignoring ignored: IgnoreList) throws {
        try Task.checkCancellation()
        guard Self.changes.try() else { throw Failure.changed }
        defer { Self.changes.unlock() }
        let (stamp, records) = try records()
        guard entry.issue == nil, records.contains(entry.record), original(entry.record.name) == entry.original,
              !ignored.overlaps(entry.original), !ignored.overlaps(vault), let parent = localDownloads()
        else { throw Failure.changed }
        let source = try openVault(create: false)
        defer { close(source) }
        let dest = Darwin.open(downloads.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW_ANY)
        guard dest >= 0 else { throw Failure.changed }
        defer { close(dest) }
        var info = stat()
        let expected = entry.record.parent
        guard fstat(dest, &info) == 0, Stamp(info) == Stamp(parent),
              info.st_dev == expected.device, info.st_ino == expected.inode,
              info.st_birthtimespec.tv_sec == expected.birth, info.st_birthtimespec.tv_nsec == expected.birthNanos,
              verified(entry.record, in: source) else { throw Failure.changed }
        // Preserve owner-only, non-executable mode even after an explicit restore.
        guard renameatx_np(source, entry.id.uuidString, dest, entry.record.name, UInt32(RENAME_EXCL)) == 0 else {
            throw errno == EEXIST ? Failure.occupied : Failure.changed
        }
        guard fstatat(dest, entry.record.name, &info, AT_SYMLINK_NOFOLLOW) == 0, FileItem.eligible(info),
              info.st_ino == entry.record.stored?.inode, info.st_size == entry.size, info.st_mode & 0o7777 == 0o600,
              (try? index.write(JSONEncoder().encode(records.filter { $0.id != entry.id }), replacing: stamp)) != nil
        else { throw Failure.checkDownloads }
    }
}
