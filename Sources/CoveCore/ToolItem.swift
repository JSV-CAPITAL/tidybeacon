import CryptoKit
import Darwin
import Foundation

public struct ToolReceipt: Sendable {
    public let item: ToolItem
    public let failure: String?
    public internal(set) var recovery: TrashRecovery?
}

/// Dependent selections must keep their original plan while reporting each move.
public struct ToolBatch: Sendable {
    let shouldStop: @Sendable () -> Bool
    let record: @Sendable (ToolReceipt) -> Void

    public init(shouldStop: @escaping @Sendable () -> Bool = { false },
                record: @escaping @Sendable (ToolReceipt) -> Void = { _ in }) {
        self.shouldStop = shouldStop
        self.record = record
    }

    func process(_ items: [ToolItem], action: (ToolItem) -> ToolReceipt) -> [ToolReceipt] {
        var results = [ToolReceipt]()
        for item in items {
            if shouldStop() { break }
            let receipt = action(item)
            record(receipt)
            results.append(receipt)
        }
        return results
    }
}

// A directory review covers its children, including hidden entries, without reading file contents.
public struct ToolItem: Identifiable, Hashable, Sendable {
    public var id: URL { url }
    public let url: URL
    public let bytes: Int64?
    public let label: String
    public let modified: Date
    private let signature: SHA256.Digest?
    private(set) var recoveryTree: Data?
    private(set) var rootStamp: Stamp?

    init(url: URL, bytes: Int64?, label: String, modified: Date = .distantPast, signature: SHA256.Digest? = nil) {
        self.url = url
        self.bytes = bytes
        self.label = label
        self.modified = modified
        self.signature = signature
    }

    static func capture(_ url: URL, label: String, accepting: ((stat) -> Bool)? = nil) throws -> ToolItem? {
        try snapshot(url, label: label, accepting: accepting, frameworkLinks: false)
    }

    // The exception for framework aliases never produces a general-purpose ToolItem or Trash receipt.
    static func appSnapshot(_ url: URL) throws -> (tree: Data, bytes: Int64)? {
        guard let item = try snapshot(url, label: "", accepting: nil, frameworkLinks: true),
              let tree = item.recoveryTree, let bytes = item.bytes else { return nil }
        return (tree, bytes)
    }

    private static func snapshot(_ url: URL, label: String, accepting: ((stat) -> Bool)?,
                                 frameworkLinks: Bool) throws -> ToolItem? {
        var digest = SHA256()
        var rootRecord = Data()
        var rootStamp: Stamp?
        var recoverable = true
        let prefix = url.path.utf8.count
        var modified = Date.distantPast
        let bytes = try walk(url, accepting: accepting) { next, info in
            let time = info.st_mtimespec
            modified = max(modified, Date(timeIntervalSince1970: Double(time.tv_sec) + Double(time.tv_nsec) / 1e9))
            let stamp = Stamp(info)
            let kind = info.st_mode & S_IFMT
            if info.st_uid != getuid() || (kind != S_IFDIR && info.st_nlink != 1) {
                recoverable = false
            } else if kind == S_IFLNK {
                if frameworkLinks, let target = AppRecovery.frameworkTarget(next, in: url, stamp: stamp) {
                    digest.update(data: Data((target + "\0").utf8))
                } else {
                    recoverable = false
                }
            }
            let record = "\0\(stamp.device):\(stamp.inode):\(stamp.time):\(stamp.nanos):\(stamp.birth):\(stamp.birthNanos):\(info.st_mode):\(info.st_size)\n"
            if next == url {
                rootStamp = stamp
                rootRecord = Data((next.absoluteString + record).utf8)
            } else {
                digest.update(data: Data(next.path.utf8.dropFirst(prefix)))
                digest.update(data: Data(record.utf8))
            }
        }
        guard let bytes else { return nil }
        // Moving the whole folder changes its name and ctime, but not its descendants' identities.
        var full = digest
        full.update(data: rootRecord)
        var item = ToolItem(url: url, bytes: bytes, label: label, modified: modified, signature: full.finalize())
        item.rootStamp = rootStamp
        if recoverable { item.recoveryTree = Data(digest.finalize()) }
        return item
    }

    // Size sorting needs no ordered signature and cannot produce a cleanup receipt.
    static func allocatedSize(_ url: URL) throws -> Int64? {
        try walk(url, record: nil)
    }

    private static func walk(_ url: URL, accepting: ((stat) -> Bool)? = nil, record: ((URL, stat) -> Void)?) throws -> Int64? {
        guard url.isFileURL, directoryInfo(url.deletingLastPathComponent()) != nil,
              let root = metadata(url), root.st_mode & S_IFMT != S_IFLNK else { return nil }
        var bytes: Int64 = 0
        var links = Set<ino_t>()
        var queue = [url]
        while let next = queue.popLast() {
            try Task.checkCancellation()
            guard next.lastPathComponent.lowercased() != ".git", let info = metadata(next),
                  accepting?(info) != false,
                  info.st_dev == root.st_dev, info.st_flags & UInt32(SF_DATALESS | UF_IMMUTABLE | SF_IMMUTABLE) == 0
            else { return nil }
            let type = info.st_mode & S_IFMT
            switch type {
            case S_IFDIR:
                guard let opened = directoryInfo(next), Stamp(opened) == Stamp(info),
                      let children = try? FileManager.default.contentsOfDirectory(at: next, includingPropertiesForKeys: [])
                else { return nil }
                queue.append(contentsOf: record == nil ? children : children.sorted { $0.absoluteString < $1.absoluteString })
            case S_IFREG, S_IFLNK:
                // Frameworks contain symlinks. Count the link itself and never traverse its destination.
                if info.st_nlink == 1 || links.insert(info.st_ino).inserted { bytes += info.st_blocks * 512 }
            default: return nil
            }
            record?(next, info)
        }
        guard let end = metadata(url), Stamp(end) == Stamp(root) else { return nil }
        return bytes
    }

    func isCurrent() -> Bool {
        signature != nil && (try? Self.capture(url, label: label)) == self
    }
}

// lsof +D can report open files AND exit 1 if another path had no match.
func directoryIsIdle(_ dir: URL, regularFile: Bool = false, shouldStop: () -> Bool = { false }) -> Bool {
    if regularFile {
        guard FileItem.capture(dir) != nil else { return false }
    } else {
        guard directoryInfo(dir) != nil else { return false }
    }
    let paths = (regularFile ? [] : ["+D"]) + [dir.path]
    return openInodes(paths, shouldStop: shouldStop, stopOnMatch: true)?.isEmpty == true
}

// Only group files on one volume. We need inode numbers, never names from command output.
func openInodes(_ paths: [String], shouldStop: () -> Bool, stopOnMatch: Bool = false) -> Set<ino_t>? {
    guard !paths.isEmpty, !shouldStop(), !Task.isCancelled else { return nil }
    let task = Process()
    let output = Pipe()
    let fd = output.fileHandleForReading.fileDescriptor
    guard fcntl(fd, F_SETFL, O_NONBLOCK) >= 0 else { return nil }
    task.executableURL = URL(fileURLWithPath: "/usr/sbin/lsof")
    task.arguments = ["-nP", "-Fi"] + paths
    task.standardInput = FileHandle.nullDevice
    task.standardOutput = output
    task.standardError = output
    do { try task.run() } catch { return nil }
    defer { if task.isRunning { task.terminate() } }
    let deadline = ContinuousClock.now + .seconds(25)
    var data = Data()
    var buffer = [UInt8](repeating: 0, count: 65_536)
    while true {
        guard !Task.isCancelled, !shouldStop(), ContinuousClock.now < deadline else { return nil }
        let running = task.isRunning
        let n = Darwin.read(fd, &buffer, buffer.count)
        if n > 0 {
            guard !stopOnMatch, data.count + n <= 8_388_608 else { return nil }
            data.append(contentsOf: buffer.prefix(n))
        } else if n < 0 && errno != EAGAIN && errno != EINTR {
            return nil
        } else if !running {
            guard n == 0, task.terminationReason == .exit else { return nil }
            return parseOpenInodes(data, status: task.terminationStatus)
        } else {
            var pending = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            if Darwin.poll(&pending, 1, 50) < 0 && errno != EINTR { return nil }
        }
    }
}

func parseOpenInodes(_ data: Data, status: Int32) -> Set<ino_t>? {
    if data.isEmpty { return status == 1 ? [] : nil }
    guard status == 0 || status == 1, data.last == 10,
          let text = String(data: data, encoding: .ascii) else { return nil }
    var inodes = Set<ino_t>()
    enum Field { case pid, file, inode }
    var last: Field?
    for line in text.dropLast().split(separator: "\n", omittingEmptySubsequences: false) {
        switch line.first {
        case "p" where last == nil || last == .inode:
            guard Int32(line.dropFirst()) != nil else { return nil }
            last = .pid
        case "f" where last == .pid || last == .inode:
            guard line.count > 1 else { return nil }
            last = .file
        case "i" where last == .file:
            guard let number = ino_t(line.dropFirst()) else { return nil }
            inodes.insert(number)
            last = .inode
        default: return nil
        }
    }
    return last == .inode ? inodes : nil
}
