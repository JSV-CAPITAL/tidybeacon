import CryptoKit
import Darwin
import Foundation

public struct ToolReceipt: Sendable {
    public let item: ToolItem
    public let failure: String?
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

    static func capture(_ url: URL, label: String) throws -> ToolItem? {
        guard url.isFileURL, directoryInfo(url.deletingLastPathComponent()) != nil,
              let root = metadata(url), root.st_mode & S_IFMT != S_IFLNK else { return nil }
        var digest = SHA256()
        var bytes: Int64 = 0
        var modified = Date.distantPast
        var links = Set<ino_t>()
        var queue = [url]
        while let next = queue.popLast() {
            try Task.checkCancellation()
            guard next.lastPathComponent.lowercased() != ".git", let info = metadata(next),
                  info.st_dev == root.st_dev, info.st_flags & UInt32(SF_DATALESS | UF_IMMUTABLE | SF_IMMUTABLE) == 0
            else { return nil }
            let type = info.st_mode & S_IFMT
            switch type {
            case S_IFDIR:
                guard let opened = directoryInfo(next), Stamp(opened) == Stamp(info),
                      let children = try? FileManager.default.contentsOfDirectory(at: next, includingPropertiesForKeys: [])
                else { return nil }
                queue.append(contentsOf: children.sorted { $0.absoluteString < $1.absoluteString })
            case S_IFREG, S_IFLNK:
                // Frameworks contain symlinks. Count the link itself and never traverse its destination.
                if info.st_nlink == 1 || links.insert(info.st_ino).inserted { bytes += info.st_blocks * 512 }
            default: return nil
            }
            let time = info.st_mtimespec
            modified = max(modified, Date(timeIntervalSince1970: Double(time.tv_sec) + Double(time.tv_nsec) / 1e9))
            let stamp = Stamp(info)
            let record = "\(next.absoluteString)\0\(stamp.device):\(stamp.inode):\(stamp.time):\(stamp.nanos):\(stamp.birth):\(stamp.birthNanos):\(info.st_size)\n"
            digest.update(data: Data(record.utf8))
        }
        guard let end = metadata(url), Stamp(end) == Stamp(root) else { return nil }
        return ToolItem(url: url, bytes: bytes, label: label, modified: modified, signature: digest.finalize())
    }

    func isCurrent() -> Bool {
        signature != nil && (try? Self.capture(url, label: label)) == self
    }
}
