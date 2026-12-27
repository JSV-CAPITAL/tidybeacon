import Darwin
import Foundation

struct SupportFile: Sendable {
    enum Failure: Error { case storage, stale, tooLarge }

    static let limit = 16 * 1024 * 1024
    let home: URL
    let filename: String

    // Resolve the directory once. Subsequent operations only address fixed names inside that directory.
    private func directory(create: Bool) throws -> Int32? {
        guard home.isFileURL, !filename.isEmpty, !filename.hasPrefix("."),
              !filename.contains("/"), !filename.contains("\0") else { throw Failure.storage }
        let support = home.appending(path: "Library/Application Support")
        let parent = Darwin.open(support.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
        guard parent >= 0 else { throw Failure.storage }
        defer { close(parent) }
        if create, mkdirat(parent, "DiskCove", 0o700) != 0, errno != EEXIST { throw Failure.storage }
        let fd = openat(parent, "DiskCove", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        if fd < 0 && errno == ENOENT && !create { return nil }
        var info = stat()
        guard fd >= 0, fstat(fd, &info) == 0, info.st_uid == getuid(), info.st_mode & 0o022 == 0 else {
            if fd >= 0 { close(fd) }
            throw Failure.storage
        }
        return fd
    }

    private func existing(_ fd: Int32) throws -> stat? {
        var info = stat()
        if fstatat(fd, filename, &info, AT_SYMLINK_NOFOLLOW) != 0 {
            if errno == ENOENT { return nil }
            throw Failure.storage
        }
        guard info.st_mode & S_IFMT == S_IFREG, info.st_uid == getuid(),
              info.st_mode & 0o022 == 0, info.st_nlink == 1 else { throw Failure.storage }
        return info
    }

    func read() throws -> (stamp: Stamp?, data: Data?) {
        guard let fd = try directory(create: false) else { return (nil, nil) }
        defer { close(fd) }
        guard let info = try existing(fd) else { return (nil, nil) }
        let stamp = Stamp(info)
        guard info.st_size > 0, info.st_size <= Self.limit else { return (stamp, nil) }
        let file = openat(fd, filename, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        if file < 0 && errno == EACCES { return (stamp, nil) }
        guard file >= 0 else { throw Failure.storage }
        let handle = FileHandle(fileDescriptor: file, closeOnDealloc: true)
        defer { try? handle.close() }
        var opened = stat()
        guard fstat(file, &opened) == 0, Stamp(opened) == stamp else { throw Failure.stale }
        let data = try? handle.read(upToCount: Int(info.st_size))
        guard try existing(fd).map(Stamp.init) == stamp else { throw Failure.stale }
        return (stamp, data?.count == Int(info.st_size) ? data : nil)
    }

    func write(_ data: Data, replacing stamp: Stamp?) throws -> Stamp {
        guard data.count <= Self.limit else { throw Failure.tooLarge }
        guard let fd = try directory(create: true) else { throw Failure.storage }
        defer { close(fd) }
        let temporary = UUID().uuidString
        let file = openat(fd, temporary, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        guard file >= 0 else { throw Failure.storage }
        defer { unlinkat(fd, temporary, 0) }
        let handle = FileHandle(fileDescriptor: file, closeOnDealloc: true)
        defer { try? handle.close() }
        try handle.write(contentsOf: data)
        try handle.synchronize()
        try Task.checkCancellation()
        guard try existing(fd).map(Stamp.init) == stamp else { throw Failure.stale }
        let flags = stamp == nil ? UInt32(RENAME_EXCL) : 0
        guard renameatx_np(fd, temporary, fd, filename, flags) == 0 else { throw Failure.storage }
        // Rename can change ctime. Return the identity of our own file after it was installed.
        var installed = stat()
        guard fstat(file, &installed) == 0, try existing(fd).map(Stamp.init) == Stamp(installed) else { throw Failure.stale }
        return Stamp(installed)
    }

    // Append a single completed result without encoding the whole activity archive again.
    func append(_ data: Data, after stamp: Stamp) throws -> Stamp {
        guard let fd = try directory(create: false) else { throw Failure.stale }
        defer { close(fd) }
        guard let info = try existing(fd), Stamp(info) == stamp,
              info.st_size <= Self.limit - data.count else { throw Failure.stale }
        let file = openat(fd, filename, O_WRONLY | O_APPEND | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard file >= 0 else { throw Failure.storage }
        let handle = FileHandle(fileDescriptor: file, closeOnDealloc: true)
        defer { try? handle.close() }
        var current = stat()
        guard fstat(file, &current) == 0, Stamp(current) == stamp, current.st_nlink == 1,
              current.st_size == info.st_size else { throw Failure.stale }
        try handle.write(contentsOf: data)
        guard fstat(file, &current) == 0, current.st_size == info.st_size + Int64(data.count),
              try existing(fd).map(Stamp.init) == Stamp(current) else { throw Failure.stale }
        return Stamp(current)
    }

    func forget(_ stamp: Stamp) throws {
        guard let fd = try directory(create: false) else { throw Failure.stale }
        defer { close(fd) }
        guard try existing(fd).map(Stamp.init) == stamp else { throw Failure.stale }
        guard unlinkat(fd, filename, 0) == 0 else { throw Failure.storage }
    }
}
