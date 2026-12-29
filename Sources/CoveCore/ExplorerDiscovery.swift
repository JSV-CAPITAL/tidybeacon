import Darwin
import Foundation

/// Retain one batch of candidates, and only the active directory prefixes between batches.
public struct ExplorerFolderReview: Identifiable, Sendable {
    // Restarting batch one must also invalidate in-flight filtering of the previous batch one.
    public let id = UUID()

    struct Checkpoint: Codable, Sendable {
        var positions = [WatchBatch.Position]()
        var batches = 0
        var examined = 0
        var eligible = 0
        var ignored = 0
        var excluded = 0
        var denied = 0
        var skipped = 0
        var bytes: Int64 = 0
    }

    let start: Checkpoint
    private let end: Checkpoint
    let ignored: IgnoreList
    private let limit: Int
    private let checks: [URL: TrashRetry.Reference]
    public let folder: URL
    public let report: Report
    public let bytes: Int64
    public var limited: Bool { !end.positions.isEmpty }
    public var batch: Int { end.batches }
    public var examined: Int { end.examined + end.ignored }
    public var eligible: Int { end.eligible }
    public var totalBytes: Int64 { end.bytes }
    public var excludedCount: Int { end.excluded }
    public var ignoredCount: Int { end.ignored }
    public var deniedCount: Int { end.denied }
    public var skippedCount: Int { end.skipped }

    private static func nextName(_ directory: WatchDirectory) throws -> String? {
        do { return try directory.nextName() }
        catch is CancellationError { throw CancellationError() }
        catch { throw SpaceInventory.Failure.changed }
    }

    private static let depth = 80

    init(_ folder: URL, scanner: Scanner, limit: Int, start: Checkpoint = Checkpoint()) throws {
        try Task.checkCancellation()
        guard (1...50_000).contains(limit), scanner.permitsExplorerFolder(folder),
              let root = directoryInfo(folder) else { throw SpaceInventory.Failure.inaccessible }
        var report = Report(scope: .space(folder), home: scanner.home)
        let stamp = Stamp(root)
        report.spaceRootStamp = stamp
        var stack = [WatchDirectory]()
        if start.positions.isEmpty {
            guard let dir = WatchDirectory(folder, expected: root, moved: false) else { throw SpaceInventory.Failure.changed }
            stack.append(dir)
        } else {
            var path = folder
            guard start.positions.count <= Self.depth else { throw SpaceInventory.Failure.changed }
            for (index, saved) in start.positions.enumerated() {
                guard !saved.moved, saved.count >= 0, scanner.permitsExplorerFolder(path),
                      let info = directoryInfo(path), Stamp(info) == saved.directory,
                      let dir = WatchDirectory(path, expected: info, moved: false) else { throw SpaceInventory.Failure.changed }
                var last: String?
                for _ in 0..<saved.count {
                    guard let name = try Self.nextName(dir) else { throw SpaceInventory.Failure.changed }
                    last = name
                }
                guard dir.position.prefix == saved.prefix else { throw SpaceInventory.Failure.changed }
                stack.append(dir)
                if index + 1 < start.positions.count {
                    guard let last, !last.hasPrefix(".") else { throw SpaceInventory.Failure.changed }
                    path.append(component: last, directoryHint: .isDirectory)
                }
            }
        }

        var checks = [URL: TrashRetry.Reference]()
        var total: Int64 = 0
        var remaining = limit
        var end = start
        end.positions = []
        while let directory = stack.last {
            // Peek before saving a cursor so exact boundaries never create an empty last batch.
            let position = remaining == 0 ? stack.map(\.position) : []
            guard let name = try Self.nextName(directory) else { stack.removeLast(); continue }
            if remaining == 0 { end.positions = position; break }
            remaining -= 1
            if name.hasPrefix(".") { continue }
            let url = directory.directory.appending(component: name, directoryHint: .notDirectory)
            if scanner.ignored.contains(url) { report.ignored += 1; continue }
            report.examined += 1
            guard let info = metadata(url) else {
                if errno == EACCES || errno == EPERM { report.accessDenied += 1 }
                report.skip("Couldn’t inspect \(url.path).")
                continue
            }
            guard info.st_dev == root.st_dev, info.st_flags & UInt32(SF_DATALESS | UF_HIDDEN) == 0 else {
                report.excluded += 1
                continue
            }
            if info.st_mode & S_IFMT == S_IFDIR {
                let child = directory.directory.appending(component: name, directoryHint: .isDirectory)
                guard scanner.permitsExplorerFolder(child) else {
                    if directoryInfo(child) == nil, errno == EACCES || errno == EPERM {
                        report.accessDenied += 1
                        report.skip("Access denied · \(child.path)")
                    } else { report.excluded += 1 }
                    continue
                }
                guard stack.count < Self.depth, let dir = WatchDirectory(child, expected: info, moved: false) else {
                    report.skip("Couldn’t open \(child.path).")
                    continue
                }
                stack.append(dir)
                continue
            }
            let kind = SpaceCategory.file(url.pathExtension.lowercased())
            guard kind == .media || kind == .documents, let file = FileItem(url, info: info),
                  scanner.permitsExplorer(file),
                  let ref = TrashRetry.Reference(explorer: file, root: folder, directory: stamp) else {
                report.excluded += 1
                continue
            }
            guard file.allocated >= 0, file.allocated <= Int64.max - total, checks[file.url] == nil
            else { throw SpaceInventory.Failure.changed }
            checks[file.url] = ref
            report.files.append(file)
            total += file.allocated
        }
        guard directoryInfo(folder).map(Stamp.init) == stamp, scanner.permitsExplorerFolder(folder),
              stack.allSatisfy({ directoryInfo($0.directory).map(Stamp.init) == $0.position.directory }),
              total <= Int64.max - start.bytes else { throw SpaceInventory.Failure.changed }
        report.files.sort { $0.allocated == $1.allocated ? $0.url.path < $1.url.path : $0.allocated > $1.allocated }
        try Task.checkCancellation()
        end.batches += 1
        end.examined += report.examined
        end.eligible += report.files.count
        end.ignored += report.ignored
        end.excluded += report.excluded
        end.denied += report.accessDenied
        end.skipped += report.skipped
        end.bytes += total
        self.start = start
        self.end = end
        self.folder = folder
        self.limit = limit
        self.report = report
        self.ignored = scanner.ignored
        self.checks = checks
        bytes = total
    }

    public func continuing(using scanner: Scanner) async throws -> Self {
        guard limited, scanner.home == report.home, scanner.ignored == ignored else { throw SpaceInventory.Failure.changed }
        return try Self(folder, scanner: scanner, limit: limit, start: end)
    }

    public func restarting(using scanner: Scanner) async throws -> Self {
        guard scanner.home == report.home, let original = report.spaceRootStamp,
              let current = directoryInfo(folder), TrashRecovery.sameObject(original, current)
        else { throw SpaceInventory.Failure.changed }
        let next = try Self(folder, scanner: scanner, limit: limit)
        guard next.report.spaceRootStamp == Stamp(current) else { throw SpaceInventory.Failure.changed }
        return next
    }

    @discardableResult
    public func mark(_ file: FileItem, in marks: inout ExplorerSelection) -> Bool {
        guard let ref = checks[file.url], file.stamp == ref.stamp, marks.count < BulkCleanup.capacity else { return false }
        return marks.insert(file, check: ref)
    }

    public func adding(_ urls: Set<URL>, to prior: ExplorerSelection, using scanner: Scanner) async throws -> ExplorerSelection {
        var next = prior
        for file in report.files where urls.contains(file.url) {
            try Task.checkCancellation()
            guard let ref = checks[file.url], ref.matchesFolders(), scanner.permitsExplorer(file),
                  mark(file, in: &next) else { throw SpaceInventory.Failure.selection }
        }
        guard !urls.isEmpty, next.count - prior.count == urls.count else { throw SpaceInventory.Failure.selection }
        return next
    }
}
