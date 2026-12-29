import Darwin
import Foundation

public enum SpaceCategory: String, Sendable, CaseIterable {
    case applications = "Applications"
    case developer = "Developer files"
    case documents = "Documents"
    case media = "Photos, video & audio"
    case caches = "Caches & logs"
    case models = "AI models"
    case cloud = "Cloud files on disk"
    case other = "Other measured files"

    fileprivate static func folder(_ name: String, in container: String, parent: Self?) -> Self? {
        if parent == .cloud || (container == "Mobile Documents" && name == "com~apple~CloudDocs") ||
            (container == "CloudStorage" && CloudProvider.client(name) != nil) { return .cloud }
        if parent == .applications || parent == .models || parent == .media { return parent }
        switch name {
        case ".ollama", "huggingface", ".lmstudio": return .models
        case "Caches", "Logs", ".cache": return .caches
        case "Developer", "DerivedData", "node_modules", ".git", ".swiftpm", ".build", "Xcode", ".cargo":
            return .developer
        default:
            if name.hasSuffix(".app") { return .applications }
            if name.hasSuffix(".photoslibrary") { return .media }
            return parent
        }
    }

    static func file(_ ext: String) -> Self {
        switch ext {
        case "gguf", "safetensors", "mlmodel": .models
        case "doc", "docx", "pages", "numbers", "key", "pdf", "txt", "md", "csv", "xls", "xlsx", "ppt", "pptx", "rtf":
            .documents
        case "png", "jpg", "jpeg", "heic", "gif", "webp", "tif", "tiff", "mov", "mp4", "m4v", "mkv", "avi", "wav", "mp3", "m4a", "flac":
            .media
        case "swift", "py", "js", "ts", "rs", "go", "cpp", "java", "o": .developer
        case "log", "crash", "ips": .caches
        default: .other
        }
    }
}

/// Keep only relative names in memory. Preserve identity for preview and individual file review.
final class SpacePreview: Sendable {
    let stamp: Stamp
    let canPreview: Bool
    init(_ info: stat, canPreview: Bool) {
        stamp = Stamp(info)
        self.canPreview = canPreview
    }
}

public extension SpaceEntry {
    var canPreview: Bool { preview?.canPreview == true }

    func previewURL() -> URL? {
        guard let preview, preview.canPreview, directoryInfo(id.deletingLastPathComponent()) != nil,
              let info = metadata(id), FileItem.eligible(info), Stamp(info) == preview.stamp else { return nil }
        return id
    }
}

private struct Node: Sendable {
    let name: String
    var allocated: Int64 = 0
    var count = 0
    var children: [Node]?
    var preview: SpacePreview?

    func entry(in directory: URL) -> SpaceEntry {
        let url = directory.appending(component: name, directoryHint: children == nil ? .notDirectory : .isDirectory)
        return SpaceEntry(id: url, folder: children != nil, allocated: allocated, count: count, preview: preview)
    }
}

// At most two batches of file URLs are resident, even during a volume scan.
private struct LargestFiles: Sendable {
    var rows = [SpaceEntry]()
    var threshold: Int64 = -1

    mutating func consider(_ file: Node, in directory: URL) {
        guard file.allocated > threshold else { return }
        rows.append(file.entry(in: directory))
        if rows.count == 2 * SpaceInventory.largestLimit {
            rows.sort { $0.allocated > $1.allocated }
            rows.removeLast(SpaceInventory.largestLimit)
            threshold = rows.last?.allocated ?? -1
        }
    }

    var sorted: [SpaceEntry] {
        Array(rows.sorted { $0.allocated > $1.allocated }.prefix(SpaceInventory.largestLimit))
    }
}

// Keep a bounded directory index independently of the file-detail budget.
private struct NestedFolders {
    var rows = [SpaceEntry]()
    var threshold: Int64 = -1
    var limited = false

    mutating func consider(_ node: Node, in directory: URL) {
        guard node.allocated > threshold else { limited = true; return }
        rows.append(node.entry(in: directory))
        if rows.count == 2 * SpaceInventory.folderLimit { trim() }
    }

    mutating func trim() {
        guard rows.count > SpaceInventory.folderLimit else { return }
        rows.sort { $0.allocated > $1.allocated }
        rows.removeLast(rows.count - SpaceInventory.folderLimit)
        threshold = rows.last?.allocated ?? -1
        limited = true
    }
}

/// Measured so far, using the same de-duplicated allocated blocks as the completed map.
public struct SpaceProgress: Sendable {
    public let files: Int
    public let measured: Int64
    public let categories: [SpaceCategory: Int64]
    public let skipped: Int
}

/// Read-only inventory. This is deliberately separate from movable file reports.
public struct SpaceInventory: Sendable {
    /// A current allocation and one in-window timestamp, never an estimate of disk growth.
    public struct Recent: Identifiable, Sendable {
        public let id: URL
        public let date: Date
        public let allocated: Int64
        public let created: Bool
    }
    public let incident: StorageTimeline.Event?
    public let recent: [Recent]
    public let recentCount: Int
    public let root: URL
    public let name: String
    public let wholeVolume: Bool
    public let used: Int64?
    public let date: Date
    public let skipped: Int
    public let ignored: Int
    public let protected: Int
    public let summarized: Bool
    private let largestFiles: [SpaceEntry]
    public let categories: [SpaceCategory: Int64]
    public var issues: [String] { Array(missing.prefix(12)) }
    public var measured: Int64 { tree.allocated }
    public var files: Int { tree.count }
    private let tree: Node
    let volumeID: String?
    let stamp: Stamp
    let resources: EnvironmentSnapshot?
    let home: URL
    let rules: IgnoreList
    let missing: [String]
    static let folderLimit = 4096
    static let folderDepth = 8
    let nestedFolders: [String: SpaceEntry]
    let nestedLimited: Bool

    public static var startup: URL { URL(filePath: "/", directoryHint: .isDirectory) }

    public static func mountedDrives() async -> [URL] {
        let keys: Set<URLResourceKey> = [.volumeIsLocalKey]
        let volumes = FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: Array(keys),
                                                            options: .skipHiddenVolumes) ?? []
        return volumes.filter {
            $0.pathComponents.count == 3 && $0.path.hasPrefix("/Volumes/") &&
                (try? $0.resourceValues(forKeys: keys))?.volumeIsLocal == true
        }.sorted { $0.path < $1.path }
    }

    enum Failure: LocalizedError {
        case inaccessible, differentVolume, changed, tooMany, selection
        var errorDescription: String? {
            switch self {
            case .inaccessible: "Select a readable local folder or volume outside the Ignore List. Links and online-only folders are excluded."
            case .differentVolume: "Choose a folder on your home volume to investigate this drop."
            case .changed: "The selected location changed or could not be read. Check your access or reconnect the drive and try again."
            case .tooMany: "This location has too many direct children or hard links to map safely. Choose a smaller folder."
            case .selection: "A selection changed, became inaccessible or is protected. No files were moved. Rescan and review your selection."
            }
        }
    }

    public enum CoverageIssue: String, Error, Codable, Sendable {
        case missing, inaccessible, excluded, replaced, changed, unsupported, entryLimit, timeLimit, unaligned, interrupted, volume, approval, multiPass

        var canNarrow: Bool {
            switch self {
            case .inaccessible, .excluded, .changed, .unsupported, .entryLimit, .timeLimit: true
            default: false
            }
        }

        public var reason: String {
            switch self {
            case .missing: "Folder missing."
            case .inaccessible: "Couldn’t read the folder or all its contents."
            case .excluded: "Excluded or overlapping another location."
            case .replaced: "The selected folder was replaced."
            case .changed: "Contents changed during measurement."
            case .unsupported: "Protected, linked, nonlocal or shared items prevented a full total."
            case .entryLimit: "Over 50,000 entries."
            case .timeLimit: "Four-second measurement limit reached."
            case .multiPass: "Measured across several checks. No total at this disk reading."
            case .unaligned: "Outside the 20-second disk comparison window."
            case .interrupted: "Check interrupted before a result was saved."
            case .volume: "No comparable disk reading."
            case .approval: "Couldn’t verify helper approval. Check Login Items."
            }
        }
    }

    /// Background totals have stricter coverage requirements and never build a file index.
    struct AggregateLimit {
        let root: Stamp
        let entries: Int
        let deadline: ContinuousClock.Instant
        var pass: FolderSurvey.Pass?
    }

    // A partial walk may identify complete individual resources, never a usable folder total.
    struct PartialAggregate: Error {
        let issue: CoverageIssue
        let resources: EnvironmentSnapshot
    }

    init(_ url: URL, home: URL, rules: IgnoreList, volumeRoot: URL? = nil, detailBudget: Int = 128 * 1024 * 1024,
         aggregate: AggregateLimit? = nil,
         tracking: TrackedFolder? = nil, incident: StorageTimeline.Event? = nil,
         preview: (@Sendable (ScanPreview) -> Void)? = nil,
         progress: @Sendable (String, Int) -> Void) throws {
        try Task.checkCancellation()
        guard url.isFileURL, (url.host() ?? "").isEmpty, !url.pathComponents.contains(".."),
              !rules.contains(url), !Walk.protectedRoot(url),
              let info = directoryInfo(url), info.st_flags & UInt32(SF_DATALESS) == 0,
              let values = try? url.resourceValues(forKeys: [.volumeIsLocalKey, .volumeURLKey, .volumeUUIDStringKey,
                                                             .volumeTotalCapacityKey, .volumeAvailableCapacityKey]),
              values.volumeIsLocal == true else { throw Failure.inaccessible }
        if let aggregate {
            guard Stamp(info) == aggregate.root, info.st_uid == getuid(), info.st_dev == directoryInfo(home)?.st_dev
            else { throw Failure.changed }
        }
        if incident != nil {
            guard let local = directoryInfo(home), local.st_dev == info.st_dev,
                  !url.path.hasPrefix("/Volumes/") else { throw Failure.differentVolume }
        }
        self.incident = incident
        self.home = home
        self.rules = rules
        root = url
        stamp = Stamp(info)
        wholeVolume = url.path == "/" || (volumeRoot ?? values.volume)?.path == url.path
        name = url.path == "/" ? "Startup Disk" : url.lastPathComponent
        volumeID = values.volumeUUIDString
        if wholeVolume, let total = values.volumeTotalCapacity, let free = values.volumeAvailableCapacity,
           total >= free, free >= 0 { used = Int64(total - free) }
        else { used = nil }
        var walk = Walk(device: info.st_dev, home: home, incident: incident, rules: rules, hasRules: !rules.paths.isEmpty,
                        volume: wholeVolume, budget: detailBudget, tracking: tracking, preview: preview, aggregate: aggregate)
        let parts = url.pathComponents
        let rootCategory = parts.indices.dropFirst(wholeVolume ? parts.count : 1).reduce(nil as SpaceCategory?) {
            SpaceCategory.folder(parts[$1], in: parts[$1 - 1], parent: $0)
        }
        progress("Measuring \(name)", 0)
        let measuredTree: Node?
        do {
            measuredTree = try walk.folder(url, expected: info, category: rootCategory, depth: 0, progress: progress)
        } catch let issue as CoverageIssue where aggregate != nil && tracking != nil {
            throw PartialAggregate(issue: issue, resources: walk.snapshot)
        }
        if walk.linked || aggregate?.pass?.linked == true {
            throw PartialAggregate(issue: .unsupported, resources: walk.snapshot)
        }
        guard let tree = measuredTree, let end = directoryInfo(url), info.st_dev == end.st_dev, info.st_ino == end.st_ino,
              info.st_birthtimespec.tv_sec == end.st_birthtimespec.tv_sec,
              info.st_birthtimespec.tv_nsec == end.st_birthtimespec.tv_nsec else { throw Failure.changed }
        try Task.checkCancellation()
        self.tree = tree
        walk.snapshot.trim()
        resources = tracking == nil ? nil : walk.snapshot
        categories = walk.categories
        skipped = walk.skipped
        ignored = walk.ignored
        protected = walk.protected
        summarized = walk.budget < 0
        largestFiles = walk.largest.sorted
        recent = walk.recent
        recentCount = walk.recentCount
        walk.folders.trim()
        var nested = [String: SpaceEntry]()
        for entry in walk.folders.rows {
            try Task.checkCancellation()
            let key = entry.id.pathComponents.dropFirst(parts.count).joined(separator: "/")
            // Canonically equivalent spellings can be distinct on some external file systems.
            guard nested.updateValue(entry, forKey: key) == nil else {
                nested.removeAll()
                walk.folders.limited = true
                break
            }
        }
        nestedFolders = nested
        nestedLimited = walk.folders.limited
        missing = walk.missing.sorted()
        date = Date()
    }

    public static let largestLimit = 1000

    public func entries(in folder: URL, largest: Bool) async -> [SpaceEntry] {
        guard folder.pathComponents.starts(with: root.pathComponents) else { return [] }
        if largest, folder.path == root.path { return largestFiles }
        var node = tree
        for name in folder.pathComponents.dropFirst(root.pathComponents.count) {
            guard let next = node.children?.first(where: { $0.name == name }) else { return [] }
            node = next
        }
        guard largest else {
            return (node.children ?? []).map { $0.entry(in: folder) }.sorted { $0.allocated > $1.allocated }
        }
        var result = LargestFiles()
        func collect(_ current: Node, in dir: URL) {
            for item in current.children ?? [] {
                if Task.isCancelled { return }
                if item.allocated <= result.threshold { continue }
                if item.children != nil {
                    collect(item, in: dir.appending(component: item.name, directoryHint: .isDirectory))
                } else {
                    result.consider(item, in: dir)
                }
            }
        }
        collect(node, in: folder)
        return result.sorted
    }
}

public extension Scanner {
    func explore(_ url: URL, investigating event: StorageTimeline.Event? = nil,
                 progress: @Sendable (String, Int) -> Void = { _, _ in }) throws -> SpaceInventory {
        try SpaceInventory(url, home: home, rules: ignored, incident: event, preview: onPreview, progress: progress)
    }
}

private struct Walk {
    let device: dev_t
    let home: URL
    let incident: StorageTimeline.Event?
    let rules: IgnoreList
    let hasRules: Bool
    let volume: Bool
    var budget: Int
    let tracking: TrackedFolder?
    let preview: (@Sendable (ScanPreview) -> Void)?
    let aggregate: SpaceInventory.AggregateLimit?
    var measuredFiles = 0
    var nextPreview = ContinuousClock.Instant.now
    private static let owner = getuid()
    var snapshot = EnvironmentSnapshot()
    var ambiguous = 0
    var linked = false
    var largest = LargestFiles()
    var recent = [SpaceInventory.Recent]()
    var recentCount = 0
    var folders = NestedFolders()
    var examined = 0
    var skipped = 0
    var ignored = 0
    var protected = 0
    var missing = [String]()
    var links = Set<ino_t>()
    var categories = [SpaceCategory: Int64]()
    private static let restricted = Set(["/private/var/db", "/private/var/root", "/private/var/audit",
                                         "/private/var/protected", "/private/etc", "/Library/Keychains"])
    private static let privateNames: Set<String> = ["Keychains", ".ssh", ".gnupg"]

    static func protectedRoot(_ url: URL) -> Bool {
        // A focused scan must respect the same exclusions as traversal from the volume root.
        let parts = url.pathComponents
        if !privateNames.isDisjoint(with: parts) { return true }
        if parts.count >= 3, parts[1] == "Users", parts[2] != "Shared" {
            let home = URL(filePath: "/Users").appending(component: parts[2], directoryHint: .isDirectory)
            guard let owner = directoryInfo(home), owner.st_uid == getuid() else { return true }
        }
        let path = url.path
        return restricted.union(["/System/Volumes"]).contains { path == $0 || path.hasPrefix($0 + "/") }
    }

    mutating func skip(_ url: URL) {
        skipped += 1
        if missing.count < 4096 { missing.append(url.path) }
    }

    // Rank during traversal so a recent change can surface even outside the largest-files index.
    mutating func considerRecent(_ file: Node, info: stat, directory: URL, eligible: inout Bool?) {
        guard let incident, eligible != false, file.allocated > 0, FileItem.eligible(info),
              !file.name.hasPrefix("."), file.name.rangeOfCharacter(from: .controlCharacters) == nil else { return }
        let window = incident.start.date...incident.low.date
        let birth = Date(timeIntervalSince1970: Double(info.st_birthtimespec.tv_sec) + Double(info.st_birthtimespec.tv_nsec) / 1e9)
        let modified = Date(timeIntervalSince1970: Double(info.st_mtimespec.tv_sec) + Double(info.st_mtimespec.tv_nsec) / 1e9)
        let created = window.contains(birth)
        guard birth <= window.upperBound, created || window.contains(modified) else { return }
        if eligible == nil {
            eligible = directory.path == home.path || WatchedFolder.allowed(directory, home: home)
        }
        let url = directory.appending(component: file.name, directoryHint: .notDirectory)
        guard eligible == true, !MalwareScanner.sensitive(url),
              !["basedisk", "datadisk", "diffdisk", "docker.raw"].contains(file.name.lowercased()),
              !["vmdk", "vhd", "vhdx", "vdi", "qcow2", "sparseimage", "asif"].contains(url.pathExtension.lowercased()),
              !FileManager.default.isUbiquitousItem(at: url) else { return }
        recentCount += 1
        if recent.count == 32, let last = recent.last, file.allocated <= last.allocated { return }
        let index = recent.firstIndex { $0.allocated < file.allocated } ?? recent.endIndex
        recent.insert(.init(id: url, date: created ? birth : modified, allocated: file.allocated, created: created), at: index)
        if recent.count > 32 { recent.removeLast() }
    }

    // Hold each directory open and reject replaced parents. Never open file contents.
    mutating func folder(_ url: URL, expected: stat, category: SpaceCategory?, depth: Int,
                         progress: @Sendable (String, Int) -> Void) throws -> Node? {
        try Task.checkCancellation()
        guard depth < 80 else { return nil }
        let fd = Darwin.open(url.path, O_DIRECTORY | O_RDONLY | O_NOFOLLOW_ANY | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        guard let stream = fdopendir(fd) else { close(fd); return nil }
        defer { closedir(stream) }
        var current = stat()
        guard fstat(fd, &current) == 0, current.st_dev == device, current.st_ino == expected.st_ino else { return nil }
        if aggregate != nil && Stamp(current) != Stamp(expected) { throw SpaceInventory.Failure.changed }
        let pass = aggregate?.pass
        let frame = try pass?.enter(Stamp(current))
        defer { pass?.leave() }
        var result = Node(name: url.lastPathComponent, children: [])
        var eligible: Bool?
        func boundary(_ limit: SpaceInventory.CoverageIssue) -> SpaceInventory.CoverageIssue {
            if ignored > 0 { return .excluded }
            if protected > 0 { return .unsupported }
            if skipped > 0 { return .inaccessible }
            pass?.pause(entries: examined, linked: linked)
            return limit
        }
        while true {
            try Task.checkCancellation()
            if let aggregate, ContinuousClock.now >= aggregate.deadline { throw boundary(.timeLimit) }
            errno = 0
            guard let next = readdir(stream) else {
                if frame?.replaying == true { throw SpaceInventory.CoverageIssue.changed }
                if errno != 0 { skip(url) }
                break
            }
            let count = Int(next.pointee.d_namlen)
            let component = withUnsafeBytes(of: &next.pointee.d_name) { String(bytes: $0.prefix(count), encoding: .utf8) }
            guard let name = component else { skip(url); continue }
            if name == "." || name == ".." { continue }
            let reopening = frame?.replaying == true
            if reopening, let frame {
                try frame.record(name)
                if frame.replaying || !frame.reopensChild { continue }
            } else {
                if let aggregate, examined >= aggregate.entries { throw boundary(.entryLimit) }
                try frame?.record(name)
                examined += 1
                if examined.isMultiple(of: 4096) { progress("Measuring storage", examined) }
            }
            if hasRules && rules.contains(url.appending(component: name, directoryHint: .notDirectory)) {
                ignored += 1
                continue
            }
            var info = stat()
            guard fstatat(fd, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
                if reopening { throw SpaceInventory.CoverageIssue.changed }
                skip(url.appending(component: name, directoryHint: .notDirectory))
                continue
            }
            if reopening, info.st_mode & S_IFMT != S_IFDIR { throw SpaceInventory.CoverageIssue.changed }
            guard info.st_dev == device, info.st_flags & UInt32(SF_DATALESS) == 0 else {
                if aggregate != nil { throw SpaceInventory.CoverageIssue.unsupported }
                ambiguous += 1
                snapshot.partial = true
                continue
            }
            let child: Node
            if aggregate != nil, info.st_uid != Self.owner { throw SpaceInventory.CoverageIssue.unsupported }
            switch info.st_mode & S_IFMT {
            case S_IFDIR:
                // macOS exposes the startup Data tree twice through firmlinks.
                if name == "Volumes" && (url.path == "/" || url.path == "/System") { continue }
                if [".Trashes", ".Spotlight-V100", ".fseventsd", ".DocumentRevisions-V100"].contains(name) {
                    if aggregate != nil { throw SpaceInventory.CoverageIssue.unsupported }
                    continue
                }
                let folderURL = url.appending(component: name, directoryHint: .isDirectory)
                if (depth <= 1 && url.lastPathComponent == "Users" && name != "Shared" && info.st_uid != getuid() &&
                    (volume || url.path == "/Users")) || (depth <= 2 && Self.restricted.contains(folderURL.path)) ||
                    Self.privateNames.contains(name) {
                    protected += 1
                    continue
                }
                let kind = SpaceCategory.folder(name, in: url.lastPathComponent, parent: category)
                if tracking != nil, info.st_uid != Self.owner { skip(folderURL); continue }
                let prior = ambiguous + protected + ignored + skipped
                guard let nested = try folder(folderURL, expected: info, category: kind,
                                              depth: depth + 1, progress: progress) else { skip(folderURL); continue }
                if depth == 0, let tracking, tracking == .runs || tracking == .worktrees {
                    var after = stat()
                    if !reopening, prior == ambiguous + protected + ignored + skipped, tracking.acceptsResource(name),
                       fstatat(fd, name, &after, AT_SYMLINK_NOFOLLOW) == 0, Stamp(after) == Stamp(info) {
                        snapshot.append(name, info: info, bytes: nested.allocated)
                    } else { snapshot.partial = true }
                }
                guard nested.count > 0 else { continue }
                child = nested
                if aggregate == nil && depth > 0 && depth < SpaceInventory.folderDepth {
                    folders.consider(nested, in: url)
                }
            case S_IFREG:
                if let tracking, tracking != .runs && tracking != .worktrees, depth <= 2,
                   ["basedisk", "diffdisk", "datadisk", "Docker.raw", "Docker.qcow2"].contains(name) {
                    let path = (url.pathComponents.suffix(depth) + [name]).joined(separator: "/")
                    if tracking.acceptsResource(path) {
                        if info.st_nlink == 1, current.st_uid == Self.owner, info.st_blocks >= 0,
                           info.st_blocks <= Int64.max / 512 {
                            snapshot.append(path, info: info, bytes: info.st_blocks * 512)
                        } else { snapshot.partial = true }
                    }
                }
                if aggregate != nil {
                    guard info.st_nlink == 1, info.st_blocks >= 0, info.st_blocks <= (Int64.max - result.allocated) / 512
                    else { throw SpaceInventory.CoverageIssue.unsupported }
                    try pass?.add(info.st_blocks * 512)
                    result.allocated += info.st_blocks * 512
                    result.count += 1
                    continue
                }
                if tracking != nil, info.st_nlink != 1 || info.st_uid != Self.owner {
                    ambiguous += 1
                    snapshot.partial = true
                }
                guard info.st_blocks >= 0, info.st_blocks <= Int64.max / 512,
                      info.st_nlink == 1 || links.insert(info.st_ino).inserted else { continue }
                guard links.count < 1_000_000 else { throw SpaceInventory.Failure.tooMany }
                let allocated = info.st_blocks * 512
                let ext = category == nil ? (name as NSString).pathExtension.lowercased() : ""
                let kind = category ?? SpaceCategory.file(ext)
                guard allocated <= Int64.max - categories[kind, default: 0] else { throw SpaceInventory.Failure.changed }
                categories[kind, default: 0] += allocated
                if let preview {
                    measuredFiles += 1
                    if (measuredFiles == 1 || measuredFiles.isMultiple(of: 128)), ContinuousClock.now >= nextPreview {
                        guard let bytes = CleanupOutcome.total(categories.values.lazy.map { Optional($0) }) else {
                            throw SpaceInventory.Failure.changed
                        }
                        preview(.space(.init(files: measuredFiles, measured: bytes, categories: categories, skipped: skipped)))
                        nextPreview = .now + .milliseconds(150)
                        try Task.checkCancellation()
                    }
                }
                let previewable = kind == .documents || kind == .media
                let reviewable = incident == nil && category == nil && (previewable || ExplorerSelection.archives.contains(ext)) &&
                    !name.hasPrefix(".") && FileItem.eligible(info)
                child = Node(name: name, allocated: allocated, count: 1,
                             preview: reviewable ? SpacePreview(info, canPreview: previewable) : nil)
                largest.consider(child, in: url)
                if incident != nil { considerRecent(child, info: info, directory: url, eligible: &eligible) }
            case S_IFLNK where aggregate != nil:
                guard tracking != nil else { throw SpaceInventory.CoverageIssue.unsupported }
                // Count owned regular files inside a worktree with links. Never follow or count the links.
                linked = true
                continue
            default: continue
            }
            guard child.allocated <= Int64.max - result.allocated else { throw SpaceInventory.Failure.changed }
            result.count += child.count
            result.allocated += child.allocated
            if aggregate != nil { continue }
            // Keep measuring after the index budget fills. A focused scan can expand a summarized folder.
            if depth > 0 {
                if budget < 0 { continue }
                budget -= 96 + count
                if budget < 0 { continue }
            } else {
                guard (result.children?.count ?? 0) < 100_000 else { throw SpaceInventory.Failure.tooMany }
            }
            result.children?.append(child)
        }
        if aggregate != nil {
            guard fstat(fd, &current) == 0, Stamp(current) == Stamp(expected) else { throw SpaceInventory.Failure.changed }
        }
        if depth == 0 && budget < 0 {
            for index in 0..<(result.children?.count ?? 0) where result.children?[index].children != nil {
                result.children?[index].children = []
            }
        }
        return result
    }
}
