import Darwin
import Foundation

extension AdvancedStorage {
    public struct Environment: Identifiable, Sendable {
        public var id: URL { url }
        public let url: URL
        public let name: String
        public let bytes: Int64
        public let detail: String
        public internal(set) var needsReview = false
    }

    // Read-only inventories can measure worktrees. They must never produce ToolItems.
    public static func environmentBytes(_ folder: URL, home: URL, ignoring ignored: IgnoreList) throws -> Int64? {
        try Task.checkCancellation()
        guard folder.pathComponents.starts(with: home.pathComponents), folder != home,
              !folder.pathComponents.contains(".."), !ignored.contains(folder),
              let info = directoryInfo(folder), info.st_uid == getuid(),
              info.st_dev == directoryInfo(home)?.st_dev, info.st_flags & UInt32(SF_DATALESS) == 0 else { return nil }
        let inventory = try? SpaceInventory(folder, home: home, rules: ignored, detailBudget: 0) { _, _ in }
        try Task.checkCancellation()
        guard let inventory, inventory.skipped == 0, inventory.ignored == 0,
              inventory.protected == 0, inventory.stamp == Stamp(info) else { return nil }
        return inventory.measured
    }

    // Harness markers use LC_ALL=C ps -o lstart, a local time with whole-second precision.
    private static let processDate: DateFormatter = {
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.timeZone = .autoupdatingCurrent
        format.dateFormat = "EEE MMM d HH:mm:ss yyyy"
        return format
    }()

    static func runDetail(_ folder: URL, ignoring ignored: IgnoreList, now: Date) -> (detail: String, needsReview: Bool) {
        let unknown = ("Run status unknown", false)
        let marker = folder.appending(path: ".harness-run.json")
        guard !ignored.contains(marker), let directory = directoryInfo(folder),
              directory.st_uid == getuid(), directory.st_mode & 0o022 == 0,
              let file = FileItem.capture(marker), file.size <= 65_536,
              let data = try? Duplicates.withFile(file, { handle, info -> Data? in
                  guard info.st_mode & 0o022 == 0 else { return nil }
                  return try handle.read(upToCount: Int(file.size))
              }), data.count == file.size,
              let values = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              values["schema"] as? String == "harness-run-v1", values["owner"] as? String == "codex-harness",
              values["host"] as? String == ProcessInfo.processInfo.hostName,
              values["runId"] as? String == folder.lastPathComponent,
              (values["repo"] as? String)?.hasPrefix("/") == true,
              let resources = values["resources"] as? [String: Any],
              ["worktrees", "images", "tmpDirs"].allSatisfy({ resources[$0] is [Any] }),
              let kind = values["kind"] as? String, ["unit", "qa", "clearance", "release-prep", "other"].contains(kind),
              let pid = values["pid"] as? Int32, pid > 1,
              let pidStart = values["pidStart"] as? String, pidStart.utf8.count <= 32,
              let timestamp = values["startedAt"] as? String,
              timestamp.wholeMatch(of: /\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d(\.\d{1,9})?(Z|[+-]\d\d:\d\d)/) != nil,
              let start = try? Date.ISO8601FormatStyle(includingFractionalSeconds: timestamp.contains(".")).parse(timestamp),
              start <= now else { return unknown }
        let recorded = pidStart.split(separator: " ").joined(separator: " ")
        guard let launched = processDate.date(from: recorded), processDate.string(from: launched) == recorded,
              launched <= start else { return unknown }
        if let process = AppUsage.read(pid: pid) {
            let actual = Date(timeIntervalSince1970: TimeInterval(process.startSeconds))
            guard processDate.string(from: actual) == recorded else {
                return ("PID start differs · Owner unverified", false)
            }
            return ("Owner PID in use", false)
        }
        // A refused process query is not evidence that the owner has exited.
        guard kill(pid, 0) == -1, errno == ESRCH else { return unknown }
        guard now.timeIntervalSince(start) >= 2 * 3600 else { return ("Owner process exited · Check the harness", false) }
        return ("Owner exited · Started \(start.formatted(date: .abbreviated, time: .shortened))", true)
    }

    public func environments(project: URL? = nil, ignoring ignored: IgnoreList = .init()) throws
        -> (items: [Environment], skipped: Int) {
        var items = [Environment]()
        var skipped = 0
        func children(_ folder: URL) throws -> [URL] {
            try Task.checkCancellation()
            guard !ignored.contains(folder) else { return [] }
            if metadata(folder) == nil, errno == ENOENT { return [] }
            guard safe(folder), let list = try? FileManager.default.contentsOfDirectory(
                at: folder, includingPropertiesForKeys: [], options: .skipsHiddenFiles
            ) else { skipped += 1; return [] }
            return list
        }
        func addFolder(_ folder: URL, name: String, detail: String, needsReview: Bool = false) throws {
            if ignored.contains(folder) { return }
            guard let size = try Self.environmentBytes(folder, home: home, ignoring: ignored)
            else { skipped += 1; return }
            if size > 0 { items.append(Environment(url: folder, name: name, bytes: size, detail: detail, needsReview: needsReview)) }
        }
        if let project {
            let parts = project.pathComponents.dropFirst(home.pathComponents.count)
            guard project.pathComponents.starts(with: home.pathComponents), !parts.isEmpty,
                  parts.allSatisfy({ !$0.hasPrefix(".") && $0 != "Library" }), !ignored.contains(project),
                  let info = directoryInfo(project), info.st_uid == getuid(), info.st_flags & UInt32(SF_DATALESS) == 0
            else { throw ScanError.unsupportedFolder }
            for name in [".build", ".gradle", ".next", "build", "dist", "target", "node_modules", ".venv",
                         ".worktrees", "coverage", "test-results", ".turbo", ".nuxt", ".pytest_cache", ".mypy_cache",
                         ".ruff_cache", ".tox", "__pycache__", "DerivedData", "xcresults", "playwright-report"] {
                try Task.checkCancellation()
                let dir = project.appending(component: name, directoryHint: .isDirectory)
                if ignored.contains(dir) || (metadata(dir) == nil && errno == ENOENT) { continue }
                try addFolder(dir, name: name, detail: "Project data · Review with the project’s tools")
            }
        } else {
            for (path, label) in [("Library/Containers/com.docker.docker/Data/vms", "Docker Desktop"),
                                  (".colima/_lima", "Colima"), (".lima", "Lima")] {
                let base = home.appending(path: path, directoryHint: .isDirectory)
                for dir in try children(base) {
                    try Task.checkCancellation()
                    if ignored.contains(dir) || !safe(dir) { continue }
                    let shared = dir.lastPathComponent == "_disks"
                    let profiles = shared ? try children(dir) : [dir]
                    for profile in profiles where !ignored.contains(profile) && safe(profile) {
                        let names = shared ? ["datadisk"] : label == "Docker Desktop"
                            ? ["data/Docker.raw", "data/Docker.qcow2"] : ["diffdisk", "basedisk"]
                        for name in names {
                            try Task.checkCancellation()
                            let disk = profile.appending(path: name, directoryHint: .notDirectory)
                            if ignored.contains(disk) || (metadata(disk) == nil && errno == ENOENT) { continue }
                            guard safe(disk.deletingLastPathComponent()), let file = FileItem.capture(disk)
                            else { skipped += 1; continue }
                            let logical = file.size.formatted(.byteCount(style: .file))
                            items.append(Environment(url: disk, name: "\(label) · \(profile.lastPathComponent)",
                                bytes: file.allocated, detail: "\(logical) file size · Managed virtual disk"))
                        }
                    }
                }
            }
            for (path, label) in [(".codex/worktrees", "Worktree"), (".codex/runs", "Test run")] {
                for dir in try children(home.appending(path: path, directoryHint: .isDirectory)) {
                    try Task.checkCancellation()
                    guard !ignored.contains(dir), directoryInfo(dir)?.st_uid == getuid() else { continue }
                    let state = path == ".codex/runs" ? Self.runDetail(dir, ignoring: ignored, now: now()) : ("May contain unpublished changes", false)
                    try addFolder(dir, name: "\(label) · \(dir.lastPathComponent)", detail: state.0, needsReview: state.1)
                }
            }
        }
        return (items.sorted { $0.bytes > $1.bytes }, skipped)
    }
}
