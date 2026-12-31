import CryptoKit
import Darwin
import Foundation

public enum Duplicates {
    private static let chunkSize = 256 * 1024
    public enum Issue: String, CaseIterable, Sendable {
        case changed = "Changed or no longer eligible"
        case denied = "Access denied"
        case missing = "No longer found"
        case open = "Unable to open or verify"
        case read = "Content read incomplete"
        case metadata = "Groups with unavailable metadata"

        public var guidance: String {
            switch self {
            case .changed, .missing: "Check the location and let changes finish before retrying."
            case .denied: "Check folder permissions before retrying."
            case .open, .read: "Check that the file is available locally and readable, then retry."
            case .metadata: "The group is protected. Tags, permissions or resource forks couldn’t be verified within the comparison limits."
            }
        }
    }

    private struct Unreadable: Error {
        let item: FileItem
        let reason: Issue
        init(_ file: FileItem, _ reason: Issue) { item = file; self.reason = reason }

        static func filesystem(_ file: FileItem, _ error: Int32) -> Self {
            switch error {
            case EACCES, EPERM: Self(file, .denied)
            case ENOENT, ENOTDIR: Self(file, .missing)
            case ELOOP: Self(file, .changed)
            default: Self(file, .open)
            }
        }
    }
    private struct Identity: Hashable {
        let device: dev_t
        let inode: ino_t
    }

    public static func find(
        in files: [FileItem], progress: @Sendable (Int) -> Void = { _ in }
    ) throws -> (groups: [[FileItem]], skipped: Int) {
        try find(in: files, issue: { _, _ in }, progress: progress)
    }

    static func find(in files: [FileItem], issue: (FileItem, Issue) -> Void, progress: @Sendable (Int) -> Void) throws
        -> (groups: [[FileItem]], skipped: Int) {
        try CarePacing.checkpoint()
        var sizes: [Int64: [FileItem]] = [:]
        var seen = Set<URL>()
        for file in files where file.size > 0 && seen.insert(file.url).inserted {
            try CarePacing.checkpoint()
            sizes[file.size, default: []].append(file)
        }

        var groups: [[FileItem]] = []
        var skipped = 0
        var examined = 0
        for filesBySize in sizes.values {
            try CarePacing.checkpoint()
            var candidates = filesBySize
            if filesBySize.count > 1, let size = filesBySize.first?.size, size >= 4 * 1024 * 1024 {
                // Reject obvious mismatches cheaply. A sample never establishes a match.
                var samples = [SHA256.Digest: [FileItem]]()
                for file in filesBySize {
                    do {
                        let digest = try withFile(file) { handle, _ in
                            var hash = SHA256()
                            for offset in [Int64(0), size - 32_768] {
                                try CarePacing.checkpoint()
                                guard (try? handle.seek(toOffset: UInt64(offset))) != nil,
                                      let data = try? handle.read(upToCount: 32_768), data.count == 32_768
                                else { throw Unreadable(file, .read) }
                                hash.update(data: data)
                            }
                            return hash.finalize()
                        }
                        samples[digest, default: []].append(file)
                    } catch let error as Unreadable { issue(error.item, error.reason); skipped += 1 }
                }
                candidates = samples.values.filter { $0.count > 1 }.flatMap { $0 }
                examined += filesBySize.count - candidates.count
                progress(examined)
            }
            var buckets: [SHA256.Digest: [FileItem]] = [:]
            var identities = Set<Identity>()
            for file in candidates {
                examined += 1
                if examined.isMultiple(of: 64) { progress(examined) }
                guard candidates.count > 1 else { continue }
                do {
                    let digest: SHA256.Digest? = try withFile(file) { handle, info in
                        // Different URL spellings can name the same inode on case-insensitive disks.
                        let identity = Identity(device: info.st_dev, inode: info.st_ino)
                        guard identities.insert(identity).inserted else { return nil }
                        var hash = SHA256()
                        for offset in stride(from: 0, to: file.size, by: chunkSize) {
                            try autoreleasepool { hash.update(data: try chunk(file, handle, offset)) }
                        }
                        return hash.finalize()
                    }
                    if let digest { buckets[digest, default: []].append(file) }
                } catch let error as Unreadable {
                    issue(error.item, error.reason)
                    skipped += 1
                }
            }

            // A digest only narrows the search. Confirm every match against a distinct file.
            for bucket in buckets.values where bucket.count > 1 {
                var matches: [[FileItem]] = []
                candidate: for file in bucket {
                    for index in matches.indices {
                        while let peer = matches[index].last {
                            do {
                                guard try sameBytes(peer, file) else { break }
                                matches[index].append(file)
                                continue candidate
                            } catch let failure as Unreadable {
                                issue(failure.item, failure.reason)
                                skipped += 1
                                if failure.item.url == file.url { continue candidate }
                                matches[index].removeLast()
                            }
                        }
                    }
                    matches.append([file])
                }
                for match in matches where match.count > 1 {
                    let current = try match.filter { file in
                        try CarePacing.checkpoint()
                        do { try validate(file); return true }
                        catch let error as Unreadable { issue(file, error.reason); return false }
                    }
                    skipped += match.count - current.count
                    if current.count > 1 {
                        groups.append(current.sorted {
                            ($0.modified, $0.url.path) < ($1.modified, $1.url.path)
                        })
                    }
                }
            }
        }
        progress(examined)
        try CarePacing.checkpoint()
        func savings(_ group: [FileItem]) -> (UInt64, UInt64) {
            UInt64(group[0].size).multipliedFullWidth(by: UInt64(group.count - 1))
        }
        return (groups.sorted {
            let a = savings($0), b = savings($1)
            return a == b ? $0[0].url.path < $1[0].url.path : a > b
        }, skipped)
    }

    static func fingerprint(_ item: FileItem) throws -> Data {
        try withFile(item) { handle, _ in
            var hash = SHA256()
            for offset in stride(from: 0, to: item.size, by: chunkSize) {
                try autoreleasepool { hash.update(data: try chunk(item, handle, offset)) }
            }
            return Data(hash.finalize())
        }
    }

    public static func identical(_ a: FileItem, _ b: FileItem) throws -> Bool {
        do { return try sameBytes(a, b, checkMetadata: true) }
        catch is Unreadable { return false }
    }

    public enum Protection: String, Sendable {
        case different = "Permissions or extended attributes differ, including possible Finder tags or resource forks."
        case unavailable = "Metadata changed, was unreadable or exceeded the comparison limit."
    }

    // Read only through the verified descriptor. Keep one reference per group, never persist attribute values.
    private struct Attributes: Equatable {
        let mode: mode_t
        let group: gid_t
        let flags: UInt32
        var values = [Data: Data]()

        init?(_ handle: FileHandle, _ info: stat) {
            mode = info.st_mode
            group = info.st_gid
            flags = info.st_flags
            let fd = handle.fileDescriptor
            let count = flistxattr(fd, nil, 0, 0)
            guard (0...65_536).contains(count) else { return nil }
            if count == 0 { return }
            var names = [CChar](repeating: 0, count: count)
            guard flistxattr(fd, &names, count, 0) == count, names.last == 0 else { return nil }
            var budget = 1_048_576
            var start = 0
            for i in names.indices where names[i] == 0 {
                guard i > start, values.count < 256, !Task.isCancelled else { return nil }
                let key = names.withUnsafeBytes { Data($0[start..<i]) }
                guard values[key] == nil else { return nil }
                let value: Data? = names.withUnsafeBufferPointer { buffer in
                    guard let name = buffer.baseAddress?.advanced(by: start) else { return nil }
                    let size = fgetxattr(fd, name, nil, 0, 0, 0)
                    guard (0...budget).contains(size) else { return nil }
                    var data = Data(count: size)
                    guard data.withUnsafeMutableBytes({ fgetxattr(fd, name, $0.baseAddress, size, 0, 0) }) == size
                    else { return nil }
                    return data
                }
                guard let value else { return nil }
                values[key] = value
                budget -= value.count
                start = i + 1
            }
        }
    }

    static func protection(in group: [FileItem]) throws -> Protection? {
        var reference: Attributes?
        for file in group {
            do {
                guard let attributes = try withFile(file, Attributes.init) else { return .unavailable }
                if let reference, attributes != reference { return .different }
                reference = attributes
            } catch is Unreadable { return .unavailable }
        }
        return nil
    }

    private static func sameBytes(_ a: FileItem, _ b: FileItem, checkMetadata: Bool = false) throws -> Bool {
        try CarePacing.checkpoint()
        guard a.url != b.url, a.size > 0, a.size == b.size else { return false }
        return try withFile(a) { first, left in
            try withFile(b) { second, right in
                guard left.st_dev != right.st_dev || left.st_ino != right.st_ino else { return false }
                if checkMetadata {
                    guard let original = Attributes(first, left), let retained = Attributes(second, right),
                          original == retained else { return false }
                }
                for offset in stride(from: 0, to: a.size, by: chunkSize) {
                    let equal = try autoreleasepool {
                        try chunk(a, first, offset) == chunk(b, second, offset)
                    }
                    if !equal { return false }
                }
                return true
            }
        }
    }

    private static func chunk(_ file: FileItem, _ handle: FileHandle, _ offset: Int64) throws -> Data {
        try CarePacing.checkpoint()
        let start = CarePacing.current == nil ? nil : ContinuousClock.now
        defer { if let start { CarePacing.current?.observeLatency(start.duration(to: .now)) } }
        let count = min(chunkSize, Int(file.size - offset))
        guard let data = try? handle.read(upToCount: count), data.count == count else {
            throw Unreadable(file, .read)
        }
        return data
    }

    private static func validate(_ file: FileItem) throws {
        #if compiler(>=6.2)
        // During Deep Scan verify the whole path in one lookup. The kernel rejects
        // linked ancestors and matches() rejects a link at the leaf. Never cache a verdict.
        if #available(macOS 26, *), CarePacing.current != nil {
            var info = stat()
            let error = file.url.withUnsafeFileSystemRepresentation { path -> Int32 in
                guard let path else { return ENOENT }
                return fstatat(AT_FDCWD, path, &info, AT_SYMLINK_NOFOLLOW_ANY) == 0 ? 0 : errno
            }
            if error == 0 {
                guard file.matches(info) else { throw Unreadable(file, .changed) }
                return
            }
            if error != EINVAL && error != ENOTSUP { throw Unreadable.filesystem(file, error) }
        }
        #endif
        guard directoryInfo(file.url.deletingLastPathComponent()) != nil, let info = metadata(file.url)
        else { throw Unreadable.filesystem(file, errno) }
        guard file.matches(info) else { throw Unreadable(file, .changed) }
    }

    static func withFile<T>(_ file: FileItem, _ read: (FileHandle, stat) throws -> T) throws -> T {
        try CarePacing.checkpoint()
        try validate(file)
        let fd = file.url.withUnsafeFileSystemRepresentation { path in
            path.map { Darwin.open($0, O_RDONLY | O_NOFOLLOW_ANY | O_NONBLOCK | O_CLOEXEC) } ?? -1
        }
        guard fd >= 0 else { throw Unreadable.filesystem(file, errno) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(fd, &info) == 0 else { throw Unreadable.filesystem(file, errno) }
        guard file.matches(info) else { throw Unreadable(file, .changed) }
        let result = try read(handle, info)
        guard fstat(fd, &info) == 0 else { throw Unreadable.filesystem(file, errno) }
        guard file.matches(info) else { throw Unreadable(file, .changed) }
        try validate(file)
        return result
    }
}
