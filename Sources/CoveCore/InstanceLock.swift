import Darwin
import Foundation

/// Keep this descriptor open for the whole session. Never unlink a live lock file.
public final class InstanceLock {
    private let descriptor: Int32

    public init?(at url: URL) throws {
        let fd = open(url.path, O_RDWR | O_CREAT | O_CLOEXEC | O_NOFOLLOW_ANY | O_NONBLOCK, 0o600)
        guard fd >= 0 else { throw CocoaError(.fileWriteNoPermission) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_uid == getuid(), info.st_nlink == 1 else {
            close(fd)
            throw CocoaError(.fileWriteNoPermission)
        }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            let busy = errno == EWOULDBLOCK
            close(fd)
            if busy { return nil }
            throw CocoaError(.fileLocking)
        }
        descriptor = fd
    }

    deinit { close(descriptor) }
}
