import CryptoKit
import Darwin
import Foundation

struct WatchLimits: Sendable {
    var entries = 25_000
    var files = 4096
    var bytes: Int64 = 1_073_741_824
}

/// A position in a consented scan, never a list of paths to open.
public struct WatchBatch: Codable, Sendable {
    public let started: Date
    public let since: Date
    public let latestID: UInt64
    public let missedEvents: Bool
    public fileprivate(set) var checked = 0
    public fileprivate(set) var skipped = 0
    public fileprivate(set) var alerts = 0
    fileprivate let target: ProtectionCoverage.Target
    fileprivate let rules: Data
    fileprivate var accessIssue = false
    fileprivate var unfinished = false
    fileprivate var positions = [Position]()
    fileprivate var prioritized = Set<Stamp>()
    fileprivate var priorityThrough: UInt64 = 0

    fileprivate struct Position: Codable, Sendable {
        let directory: Stamp
        let moved: Bool
        let count: Int
        let prefix: Data
    }
}

final class WatchDirectory {
    let directory: URL
    let moved: Bool
    private let stamp: Stamp
    private let stream: UnsafeMutablePointer<DIR>
    private var count = 0
    private var prefix = SHA256()

    init?(_ directory: URL, expected: stat, moved: Bool) {
        let fd = Darwin.open(directory.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW_ANY)
        guard fd >= 0 else { return nil }
        var current = stat()
        guard fstat(fd, &current) == 0, Stamp(expected) == Stamp(current),
              let stream = fdopendir(fd) else { close(fd); return nil }
        self.directory = directory
        self.stream = stream
        self.moved = moved
        stamp = Stamp(expected)
    }

    deinit { closedir(stream) }

    func nextName() throws -> String? {
        while true {
            try Task.checkCancellation()
            errno = 0
            guard let entry = readdir(stream) else {
                guard errno == 0, directoryInfo(directory).map(Stamp.init) == stamp else {
                    throw MalwareScanner.Failure.scope
                }
                return nil
            }
            let length = Int(entry.pointee.d_namlen)
            let name = withUnsafeBytes(of: &entry.pointee.d_name) { bytes in
                String(bytes: bytes.prefix(length), encoding: .utf8)
            }
            guard let name else { throw MalwareScanner.Failure.scope }
            if name == "." || name == ".." { continue }
            prefix.update(data: name.utf8CString.withUnsafeBytes { Data($0) })
            count += 1
            return name
        }
    }

    fileprivate var position: WatchBatch.Position {
        .init(directory: stamp, moved: moved, count: count, prefix: Data(prefix.finalize()))
    }
}

/// Directory seek cookies expire when the stream closes. Reopen only the active ancestors and
/// verify the order of their name prefixes before continuing at the first unprocessed entry.
final class WatchWalk {
    private let root: URL
    private var stack = [WatchDirectory]()
    private var pending: (URL, Bool)?
    private var priority = [URL]()
    private(set) var batch: WatchBatch

    init(root: URL, home: URL, scope: MalwareScope, since: Date, ignored: IgnoreList, changes: MalwareChanges,
         resuming previous: WatchBatch?, started: Date, limits: WatchLimits) throws {
        self.root = root
        guard let target = ProtectionCoverage.Target(scope) else { throw MalwareScanner.Failure.scope }
        let rules = Data(SHA256.hash(data: Data(ignored.paths.joined(separator: "\0").utf8)))
        batch = WatchBatch(started: started, since: since, latestID: changes.latestID,
                           missedEvents: changes.missedEvents, target: target, rules: rules)
        if let previous, previous.target == target, previous.since == since, previous.started <= started,
           previous.rules == rules, (!changes.missedEvents || previous.missedEvents),
           (0...1_000_000_000).contains(previous.checked), (0...1_000_000_000).contains(previous.skipped),
           (0...previous.checked).contains(previous.alerts), previous.prioritized.count <= 64,
           try restore(previous.positions, home: home, ignored: ignored) {
            batch = previous
        } else {
            stack.removeAll()
            pending = (root, false)
        }

        // Give recent events a small share of the budget. Hints cannot authorize a new path.
        let limit = min(64 - batch.prioritized.count, limits.files / 2, limits.entries / 2)
        var allowance = limits.bytes / 2
        for path in changes.recentFiles(after: batch.priorityThrough, limit: limit) {
            guard path.hasPrefix(root.path + "/"), path.rangeOfCharacter(from: .controlCharacters) == nil,
                  !path.dropFirst(root.path.count + 1).split(separator: "/", omittingEmptySubsequences: false)
                      .contains(where: { $0.isEmpty || $0.hasPrefix(".") }) else { continue }
            let file = URL(filePath: path, directoryHint: .notDirectory)
            let parent = file.deletingLastPathComponent()
            guard target != .downloads || parent.path == root.path, !ignored.contains(file),
                  WatchedFolder.allowed(parent, home: home), let info = metadata(file),
                  let item = FileItem(file, info: info), item.size <= min(allowance, 100 * 1024 * 1024),
                  !MalwareScanner.sensitive(file), !MalwareScanner.excludedFolder(file.lastPathComponent),
                  !FileManager.default.isUbiquitousItem(at: file), Downloads.isComplete(item),
                  !batch.prioritized.contains(item.stamp) else { continue }
            allowance -= info.st_size
            priority.append(file)
        }
        priority.reverse()
        batch.priorityThrough = max(batch.priorityThrough, changes.latestID)
    }

    private static let depthLimit = 96
    private static let replayLimit = 1_000_000

    private func restore(_ positions: [WatchBatch.Position], home: URL, ignored: IgnoreList) throws -> Bool {
        guard !positions.isEmpty, positions.count <= Self.depthLimit,
              batch.target != .downloads || positions.count == 1 else { return false }
        var path = root
        var budget = Self.replayLimit
        for saved in positions {
            guard saved.count > 0, saved.count <= budget, !ignored.contains(path),
                  WatchedFolder.allowed(path, home: home), let info = directoryInfo(path),
                  saved.directory == Stamp(info), let dir = WatchDirectory(path, expected: info, moved: saved.moved)
            else { return false }
            budget -= saved.count
            for _ in 1..<saved.count {
                guard try dir.nextName() != nil else { return false }
            }
            guard let name = try dir.nextName(), dir.position.prefix == saved.prefix else { return false }
            stack.append(dir)
            path = path.appending(component: name, directoryHint: .notDirectory)
            pending = (path, saved.moved)
        }
        return true
    }

    func descend(_ directory: URL, info: stat, moved: Bool) -> Bool {
        guard stack.count < Self.depthLimit, let entry = WatchDirectory(directory, expected: info, moved: moved) else { return false }
        stack.append(entry)
        return true
    }

    func next() throws -> (URL, Bool, Bool)? {
        if let file = priority.popLast() { return (file, true, true) }
        if let (url, moved) = pending {
            pending = nil
            return (url, moved, false)
        }
        while let dir = stack.last {
            if let name = try dir.nextName() {
                return (dir.directory.appending(component: name, directoryHint: .notDirectory), dir.moved, false)
            }
            stack.removeLast()
        }
        return nil
    }

    func prioritized(_ stamp: Stamp) { batch.prioritized.insert(stamp) }
    func alreadyChecked(_ stamp: Stamp) -> Bool { batch.prioritized.contains(stamp) }

    func finish(_ result: MalwareReport) throws -> MalwareReport {
        try Task.checkCancellation()
        var report = result
        report.priorChecked = batch.checked
        report.priorSkipped = batch.skipped
        report.priorAlerts = batch.alerts
        report.accessIssue = result.accessIssue || batch.accessIssue
        report.retriesUnfinished = result.retriesUnfinished || batch.unfinished
        report.scanStarted = batch.started
        guard report.truncated, !report.engineWarning, !stack.isEmpty else { return report }
        batch.positions = stack.map(\.position)
        guard batch.positions.reduce(0, { $0 + $1.count }) <= Self.replayLimit else { return report }
        batch.checked += report.checked
        batch.alerts += report.findings.count
        batch.skipped += report.skipped
        batch.accessIssue = report.accessIssue
        batch.unfinished = report.retriesUnfinished
        if try JSONEncoder().encode(batch).count <= 65_536 { report.continuation = batch }
        return report
    }
}
