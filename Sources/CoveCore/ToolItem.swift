import CryptoKit
import Darwin
import Foundation

public struct ToolReceipt: Sendable {
    public let item: ToolItem
    public let failure: String?
    public internal(set) var recovery: TrashRecovery?
}

// A directory review covers its children, including hidden entries, without reading file contents.
public struct ToolItem: Identifiable, Hashable, Sendable {
    public var id: URL { url }
    public let url: URL
    public let bytes: Int64?
    public let label: String
    public let modified: Date
    private let signature: SHA256.Digest?

    init(url: URL, bytes: Int64?, label: String, modified: Date = .distantPast, signature: SHA256.Digest? = nil) {
        self.url = url
        self.bytes = bytes
        self.label = label
        self.modified = modified
        self.signature = signature
    }

    static func capture(_ url: URL, label: String, accepting: ((stat) -> Bool)? = nil) throws -> ToolItem? {
        var digest = SHA256()
        var modified = Date.distantPast
        let bytes = try walk(url, accepting: accepting) { next, info in
            let time = info.st_mtimespec
            modified = max(modified, Date(timeIntervalSince1970: Double(time.tv_sec) + Double(time.tv_nsec) / 1e9))
            let stamp = Stamp(info)
            let record = "\(next.absoluteString)\0\(stamp.device):\(stamp.inode):\(stamp.time):\(stamp.nanos):\(stamp.birth):\(stamp.birthNanos):\(info.st_size)\n"
            digest.update(data: Data(record.utf8))
        }
        guard let bytes else { return nil }
        return ToolItem(url: url, bytes: bytes, label: label, modified: modified, signature: digest.finalize())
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
func directoryIsIdle(_ dir: URL, regularFile: Bool = false) -> Bool {
    if regularFile {
        guard FileItem.capture(dir) != nil else { return false }
    } else {
        guard directoryInfo(dir) != nil else { return false }
    }
    let task = Process()
    let output = Pipe()
    let fd = output.fileHandleForReading.fileDescriptor
    guard fcntl(fd, F_SETFL, O_NONBLOCK) >= 0 else { return false }
    task.executableURL = URL(fileURLWithPath: "/usr/sbin/lsof")
    task.arguments = ["-nP", "-F", "p"] + (regularFile ? [] : ["+D"]) + [dir.path]
    task.standardInput = FileHandle.nullDevice
    task.standardOutput = output
    task.standardError = output
    do { try task.run() } catch { return false }
    let deadline = ContinuousClock.now + .seconds(10)
    var byte: UInt8 = 0
    while task.isRunning {
        guard !Task.isCancelled, ContinuousClock.now < deadline, Darwin.read(fd, &byte, 1) <= 0 else {
            if task.isRunning { task.terminate() }
            return false
        }
        Thread.sleep(forTimeInterval: 0.025)
    }
    return task.terminationReason == .exit && task.terminationStatus == 1
        && Darwin.read(fd, &byte, 1) == 0
}
