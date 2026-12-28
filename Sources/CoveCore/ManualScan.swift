import CryptoKit
import Darwin
import Foundation

/// A checkpoint describes work already done. It cannot supply a path or authorize an action.
public struct ManualScanCheckpoint: Codable, Sendable {
    public let action: ProtectionHistory.Action
    public let started: Date
    public let checked: Int
    public let skipped: Int
    public var alerts: Int { flagged.count }
    fileprivate let visited: Int
    fileprivate let archived: Int
    fileprivate let flagged: Set<Int>
    fileprivate let context: Data
    fileprivate let prefix: Data

    public var saved: Data? {
        guard let body = try? JSONEncoder().encode(self), body.count <= 65_504 else { return nil }
        return body + Data(SHA256.hash(data: body))
    }

    public static func restore(_ data: Data, now: Date = .now) -> Self? {
        guard (33...65_536).contains(data.count) else { return nil }
        let body = data.dropLast(32)
        guard data.suffix(32) == Data(SHA256.hash(data: body)),
              let value = try? JSONDecoder().decode(Self.self, from: body),
              [.quick, .full, .custom].contains(value.action),
              (0...86_400).contains(now.timeIntervalSince(value.started)),
              (0...1_000_000_000).contains(value.visited), (0...value.visited).contains(value.checked),
              (0...value.visited - value.checked).contains(value.skipped),
              (0...value.skipped).contains(value.archived), value.alerts <= min(4096, value.checked),
              value.flagged.allSatisfy({ $0 > 0 && $0 <= value.visited }),
              value.context.count == 32, value.prefix.count == 32 else { return nil }
        return value
    }
}

enum ManualScanIssue: LocalizedError {
    case changed, limit
    var errorDescription: String? {
        switch self {
        case .changed: "The scan selection, contents, exclusions or scanner changed, or saved progress expired. Choose the same location or discard progress and scan again."
        case .limit: "This scan exceeds the saved progress limit. Review a smaller selection."
        }
    }
}

/// Rewalk the completed prefix once after a pause. Only a matching traversal may reuse previous
/// clean results. Former detections go through ClamAV again before they can appear for review.
final class ManualWalk {
    private let saved: ManualScanCheckpoint?
    private var roots: [URL]?
    private var stack = [WatchDirectory]()
    private var hash = SHA256()
    private var indexes = [URL: Int]()
    private var replayed = 0
    private var visited = 0
    private var flagged = Set<Int>()
    private var nextEntry: URL?
    private var validated = false

    init(_ saved: ManualScanCheckpoint?) { self.saved = saved }

    func begin(_ pending: [URL], ignoring rules: IgnoreList) {
        guard roots == nil else { return }
        roots = pending
        for root in pending where !rules.contains(root) {
            fingerprint(root, info: metadata(root))
        }
    }

    func descend(_ directory: URL, info: stat) -> Bool {
        guard stack.count < 96, let dir = WatchDirectory(directory, expected: info, moved: false) else { return false }
        stack.append(dir)
        return true
    }

    func next() throws -> (URL, Bool, Bool)? {
        if let saved, !validated, visited == saved.visited {
            guard Data(hash.finalize()) == saved.prefix, replayed == saved.checked + saved.archived else {
                throw ManualScanIssue.changed
            }
            validated = true
        }
        if let url = nextEntry { nextEntry = nil; return (url, false, false) }
        while let dir = stack.last {
            if let name = try dir.nextName() {
                return (dir.directory.appending(component: name, directoryHint: .notDirectory), false, false)
            }
            stack.removeLast()
        }
        if let root = roots?.popLast() { return (root, false, false) }
        guard saved == nil || validated else { throw ManualScanIssue.changed }
        return nil
    }

    func deferEntry(_ url: URL) { nextEntry = url }

    func visit(_ url: URL, info: stat?) {
        visited += 1
        fingerprint(url, info: info)
    }

    private func fingerprint(_ url: URL, info: stat?) {
        hash.update(data: Data(url.path.utf8))
        hash.update(data: Data([0]))
        if let info {
            hash.update(data: Data("\(info.st_dev):\(info.st_ino):\(info.st_ctimespec.tv_sec):\(info.st_ctimespec.tv_nsec):\(info.st_birthtimespec.tv_sec):\(info.st_birthtimespec.tv_nsec)".utf8))
        }
        hash.update(data: Data([0]))
    }

    func include(_ url: URL) -> Bool {
        hash.update(data: Data([1]))
        if let saved, visited <= saved.visited {
            replayed += 1
            if !saved.flagged.contains(visited) { return false }
        }
        indexes[url] = visited
        return true
    }

    func finish(_ report: MalwareReport) {
        for item in report.findings {
            if let index = indexes[item.id] { flagged.insert(index) }
        }
        indexes.removeAll(keepingCapacity: true)
    }

    func checkpoint(for report: MalwareReport, started: Date, context: Data) throws -> ManualScanCheckpoint? {
        guard saved == nil || validated else { return nil }
        guard flagged.count <= 4096, visited <= 1_000_000_000 else { throw ManualScanIssue.limit }
        return ManualScanCheckpoint(action: .init(report.scope), started: started, checked: report.checked,
                                    skipped: report.skipped, visited: visited, archived: report.skipCounts[.archive] ?? 0,
                                    flagged: flagged, context: context, prefix: Data(hash.finalize()))
    }
}

public extension MalwareScanner {
    func manualScan(_ scope: MalwareScope, ignoring ignored: IgnoreList, resuming saved: ManualScanCheckpoint? = nil,
                    checkpoint: @Sendable (ManualScanCheckpoint) throws -> Void,
                    progress: @Sendable (String, Int) -> Void = { _, _ in }) throws -> MalwareReport {
        let action = ProtectionHistory.Action(scope)
        guard [.quick, .full, .custom].contains(action) else { throw Failure.scope }
        let engine = try scanIdentity()
        let started = saved?.started ?? .now
        var paths = [home.path, action.rawValue]
        if case .custom(let selection) = scope { paths.append(selection.path) }
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let context = Data(SHA256.hash(data: try encoder.encode(engine) + Data((paths + ignored.paths).joined(separator: "\0").utf8)))
        if let saved {
            guard saved.action == action, saved.context == context,
                  let bytes = saved.saved, ManualScanCheckpoint.restore(bytes) != nil
            else { throw ManualScanIssue.changed }
        }
        let walk = ManualWalk(saved)
        var checked = (saved?.checked ?? 0) - (saved?.alerts ?? 0)
        var counts = [MalwareReport.Skip: Int]()
        if let archived = saved?.archived, archived > 0 { counts[.archive] = archived }
        var access = false
        var findings = [MalwareFinding]()
        while true {
            try Task.checkCancellation()
            let batch = try scanBatch(scope, ignoring: ignored, manual: walk, progress: progress)
            guard try scanIdentity() == engine else { throw ManualScanIssue.changed }
            walk.finish(batch)
            checked += batch.checked
            for (reason, count) in batch.skipCounts { counts[reason, default: 0] += count }
            findings += batch.findings
            access = access || batch.accessIssue
            var report = MalwareReport(scope: scope, checked: checked, skipCounts: counts, truncated: batch.truncated,
                                       engineWarning: batch.engineWarning, retriesUnfinished: false,
                                       accessIssue: access, findings: findings)
            report.scanStarted = started
            if !batch.truncated || batch.engineWarning { return report }
            if let next = try walk.checkpoint(for: report, started: started, context: context) {
                try checkpoint(next)
                progress("Checked so far", checked)
            } else {
                progress("Verifying previous scan", checked)
            }
        }
    }
}
