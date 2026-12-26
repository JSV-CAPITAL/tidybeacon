import Darwin
import Foundation

struct Stamp: Hashable, Sendable, Codable {
    let device: dev_t
    let inode: ino_t
    let time: Int
    let nanos: Int
    let birth: Int
    let birthNanos: Int

    init(_ info: stat) {
        device = info.st_dev
        inode = info.st_ino
        time = info.st_ctimespec.tv_sec
        nanos = info.st_ctimespec.tv_nsec
        birth = info.st_birthtimespec.tv_sec
        birthNanos = info.st_birthtimespec.tv_nsec
    }
}

func metadata(_ url: URL) -> stat? {
    var info = stat()
    let ok = url.withUnsafeFileSystemRepresentation { path in
        guard let path else { return false }
        return lstat(path, &info) == 0
    }
    return ok ? info : nil
}

// The kernel must reject links at every path component, including a swapped parent.
func directoryInfo(_ url: URL) -> stat? {
    let fd = url.withUnsafeFileSystemRepresentation {
        $0.map { Darwin.open($0, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW_ANY) } ?? -1
    }
    guard fd >= 0 else { return nil }
    defer { close(fd) }
    var info = stat()
    return fstat(fd, &info) == 0 ? info : nil
}

public struct FileItem: Identifiable, Hashable, Sendable {
    public let url: URL
    public var id: URL { url }
    public let size: Int64
    public let allocated: Int64
    public let modified: Date
    private let stamp: Stamp

    static func eligible(_ info: stat) -> Bool {
        (info.st_mode & S_IFMT) == S_IFREG && info.st_nlink == 1 && info.st_size > 0
            && info.st_uid == getuid() && (info.st_flags & UInt32(SF_DATALESS | UF_HIDDEN | UF_IMMUTABLE | SF_IMMUTABLE)) == 0
    }

    init?(_ url: URL, info: stat) {
        guard Self.eligible(info) else { return nil }
        self.url = url
        size = info.st_size
        allocated = info.st_blocks * 512
        modified = Date(timeIntervalSince1970: Double(info.st_mtimespec.tv_sec) + Double(info.st_mtimespec.tv_nsec) / 1e9)
        stamp = Stamp(info)
    }

    public static func capture(_ url: URL) -> FileItem? {
        guard directoryInfo(url.deletingLastPathComponent()) != nil, let info = metadata(url) else { return nil }
        return FileItem(url, info: info)
    }

    func matches(_ info: stat) -> Bool {
        Self.eligible(info) && stamp == Stamp(info) && size == info.st_size
    }

    public func isCurrent() -> Bool {
        guard directoryInfo(url.deletingLastPathComponent()) != nil, let info = metadata(url) else { return false }
        return matches(info)
    }
}
