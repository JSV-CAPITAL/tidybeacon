import Darwin
import Foundation

public enum Kind: String, CaseIterable, Sendable {
    case caches = "App caches"
    case logs = "Old logs"
    case installers = "Installers"
    case copies = "Duplicates"
    case similar = "Similar images"

    var path: String {
        switch self {
        case .caches: "Library/Caches"
        case .logs: "Library/Logs"
        case .installers: "Downloads"
        case .copies, .similar: ""
        }
    }

    static func protectedCacheEntry(_ url: URL) -> Bool {
        let name = url.lastPathComponent.lowercased()
        return ["db", "sqlite", "sqlite3", "plist", "lock", "ldb", "sst", "mdb",
            "keychain", "keychain-db", "pem", "key", "p12", "pfx", "kdbx", "mobileprovision",
            "backup", "pages", "numbers", "pdf", "docx", "xlsx", "pptx"].contains(url.pathExtension.lowercased())
            || ["lock", "lockfile", "current"].contains(name) || name.hasPrefix("manifest-")
            || name.hasSuffix("-wal") || name.hasSuffix("-shm") || name.hasSuffix("-journal")
    }

    func accepts(_ file: FileItem, at date: Date) -> Bool {
        let ext = file.url.pathExtension.lowercased()
        let age = date.timeIntervalSince(file.modified) / 86_400
        switch self {
        case .caches: return age >= 30 && !Self.protectedCacheEntry(file.url)
        case .logs:
            return age >= 30 && (["log", "ips", "crash"].contains(ext)
                || file.url.lastPathComponent.lowercased().hasSuffix(".log.gz"))
        case .installers: return age >= 7 && ["pkg", "dmg"].contains(ext)
        case .copies, .similar: return true
        }
    }
}

public enum Scope: Hashable, Sendable {
    case cleanup
    case downloads
    case space(URL)
    case duplicates(URL)
    case files(URL)
    case similar(URL)
}

public struct Group: Identifiable, Sendable {
    public let kind: Kind
    public let title: String
    public let files: [FileItem]
    public let bytes: Int64
    public let copyProtection: Duplicates.Protection?
    public var id: URL { files[0].url }
    init(kind: Kind, title: String, files: [FileItem], copyProtection: Duplicates.Protection? = nil) {
        self.kind = kind
        self.title = title
        self.files = files
        self.copyProtection = copyProtection
        bytes = files.reduce(0) { $0 + $1.allocated }
    }
}

public struct Report: Sendable {
    public internal(set) var scope: Scope
    let home: URL
    var spaceRootStamp: Stamp?
    var folders: [(url: URL, stamp: Stamp)] = []
    public var roots: [URL] { folders.map(\.url) }
    public internal(set) var groups: [Group] = []
    public internal(set) var copySelection: CopySelection = .oldest
    public internal(set) var photoDetails: [URL: PhotoQuality] = [:]
    public internal(set) var files: [FileItem] = []
    public var examined = 0
    public internal(set) var duplicateCoverage: DuplicateCoverage?
    public internal(set) var targetedRescan = false
    public internal(set) var ignored = 0
    public internal(set) var excluded = 0
    public internal(set) var accessDenied = 0
    public var skipped = 0
    public var issues: [String] = []
    public var date = Date()

    mutating func skip(_ reason: String) {
        skipped += 1
        if issues.count < 12 { issues.append(reason) }
    }

    public func excluding(_ rules: IgnoreList) -> Report {
        var result = self
        func kept(_ file: FileItem) -> Bool {
            if !rules.contains(file.url) { return true }
            result.ignored += 1
            return false
        }
        if result.duplicateCoverage != nil {
            result.duplicateCoverage?.clearExamples()
        }
        result.files = files.filter(kept)
        result.photoDetails = photoDetails.filter { !rules.contains($0.key) }
        result.groups = groups.compactMap { group in
            let remaining = group.files.filter(kept)
            let comparing = group.kind == .copies || group.kind == .similar
            guard remaining.count >= (comparing ? 2 : 1) else { return nil }
            return Group(kind: group.kind, title: comparing ? remaining[0].url.lastPathComponent : group.title,
                         files: remaining, copyProtection: group.copyProtection)
        }
        return result
    }
}

/// Review sections contain candidates only. Only the final inventory can build a cleanup plan.
public enum ScanPreview: Sendable {
    case check(CareCheck)
    /// Append these disjoint pages in discovery order. Only the final report can authorize a plan.
    case review(SmartCleanup.Section)
    case space(SpaceProgress)
}

public struct Scanner: Sendable {
    public var onPreview: (@Sendable (ScanPreview) -> Void)?
    let home: URL
    public var ignored = IgnoreList()
    var downloadsRoot: URL { home.appending(path: "Downloads", directoryHint: .isDirectory) }
    public init() { home = FileManager.default.homeDirectoryForCurrentUser }
    init(home: URL) { self.home = home }

    public func scan(_ scope: Scope, progress: @Sendable (String, Int) -> Void = { _, _ in }) throws -> Report {
        try scan(scope, includeInstallers: true, progress: progress)
    }

    func preview(_ category: SmartCleanup.Category, _ items: [SmartCleanup.Entry],
                 copyRoots: [(url: URL, stamp: Stamp)] = []) {
        guard let onPreview else { return }
        let size = SmartCleanup.Section.pageSize
        for start in stride(from: 0, to: items.count, by: size) {
            guard !Task.isCancelled else { return }
            let page = items.count <= size ? items : Array(items[start..<min(start + size, items.count)])
            onPreview(.review(.init(id: category, items: page, bytes: page.reduce(0) { $0 + $1.bytes },
                                    home: home, copyRoots: copyRoots)))
        }
    }

    func scan(_ scope: Scope, includeInstallers: Bool, previewCleanup: Bool = false,
              progress: @Sendable (String, Int) -> Void) throws -> Report {
        var report = Report(scope: scope, home: home)
        switch scope {
        case .downloads:
            report = try scan(.files(downloadsRoot), progress: progress)
            report.scope = .downloads
        case .cleanup:
            for kind in [Kind.caches, .logs, .installers] {
                if kind == .installers && !includeInstallers { continue }
                let root = home.appending(path: kind.path, directoryHint: .isDirectory)
                let early: SmartCleanup.Category? = previewCleanup && kind != .installers ? (kind == .caches ? .caches : .logs) : nil
                let files = try walk(root, kind: kind, report: &report, early: early, progress: progress)
                if let early, !files.count.isMultiple(of: SmartCleanup.Section.pageSize) {
                    let tail = files.count % SmartCleanup.Section.pageSize
                    preview(early, SmartCleanup.Entry.files(Array(files.suffix(tail))))
                    try CarePacing.checkpoint()
                }
                let depth = root.pathComponents.count
                let buckets = Dictionary(grouping: files) { file in
                    file.url.pathComponents[depth]
                }
                report.groups += buckets.map { name, items in
                    Group(kind: kind, title: name, files: items.sorted { $0.allocated > $1.allocated })
                }.sorted { $0.bytes > $1.bytes }
            }
        case .duplicates(let root), .space(let root), .similar(let root), .files(let root):
            guard allowed(root) else { throw ScanError.unsupportedFolder }
            let files = try walk(root, kind: nil, report: &report, progress: progress)
            if scope == .duplicates(root) || scope == .similar(root) {
                try compare(files, report: &report, progress: progress)
            } else {
                report.files = files.sorted { $0.allocated > $1.allocated }
            }
        }
        try CarePacing.checkpoint()
        report.date = Date()
        return report
    }

    func compare(_ files: [FileItem], report: inout Report, retrying prior: Report? = nil,
                 progress: @Sendable (String, Int) -> Void) throws {
        let result: (groups: [[FileItem]], skipped: Int)
        let kind: Kind
        var coverage = DuplicateCoverage(inventorySkips: report.skipped)
        if case .similar = report.scope {
            kind = .similar
            progress("Comparing images", 0)
            result = try SimilarImages.find(in: files, measured: { report.photoDetails[$0] = $1 }) {
                progress("Comparing images", $0)
            }
        } else {
            kind = .copies
            let retry = try report.comparisonCandidates(files, previous: prior, ignoring: ignored)
            coverage.rechecked = retry?.count
            let phase = retry == nil ? "Comparing file contents" : "Rechecking copies and keepers"
            progress(phase, 0)
            result = try Duplicates.find(in: retry ?? files, issue: { coverage.record($0, $1) }) { progress(phase, $0) }
        }
        report.groups = try result.groups.map { files in
            try CarePacing.checkpoint()
            let protection = kind == .copies ? try Duplicates.protection(in: files) : nil
            if protection == .unavailable { coverage.record(files[0], .metadata) }
            return Group(kind: kind, title: files[0].url.lastPathComponent, files: files, copyProtection: protection)
        }
        report.skipped += result.skipped
        if kind == .copies {
            report.skipped += coverage.counts[.metadata] ?? 0
            if !coverage.retrySizes.isEmpty, coverage.inventorySkips == 0 {
                coverage.inventory = files
                coverage.rules = ignored
            }
            coverage.requestedRoots = report.roots
            report.duplicateCoverage = coverage
            report.issues += coverage.details
        } else if result.skipped > 0 {
            report.issues.append("\(result.skipped) files couldn’t be compared.")
        }
        try CarePacing.checkpoint()
    }

    public func allowed(_ root: URL) -> Bool {
        var denied = 0
        return allowed(root, accessDenied: &denied)
    }

    func allowed(_ root: URL, accessDenied: inout Int) -> Bool {
        guard root.isFileURL, (root.host() ?? "").isEmpty, root.query() == nil, root.fragment() == nil,
              !root.path.contains("\0"), root.pathComponents.starts(with: home.pathComponents),
              root.pathComponents.count > home.pathComponents.count,
              let device = directoryInfo(home)?.st_dev else { return false }
        var dir = home
        for part in root.pathComponents.dropFirst(home.pathComponents.count) {
            dir.append(path: part, directoryHint: .isDirectory)
            guard !part.hasPrefix(".") else { return false }
            guard let info = readableDirectory(dir, accessDenied: &accessDenied), info.st_dev == device,
                  !excluded(dir) else { return false }
        }
        return (try? dir.resourceValues(forKeys: [.volumeIsLocalKey]))?.volumeIsLocal == true
            && !FileManager.default.isUbiquitousItem(at: dir)
    }

    private func readableDirectory(_ url: URL) -> stat? {
        var denied = 0
        return readableDirectory(url, accessDenied: &denied)
    }

    private func readableDirectory(_ url: URL, accessDenied: inout Int) -> stat? {
        guard let info = metadata(url) else {
            if errno == EACCES || errno == EPERM { accessDenied += 1 }
            return nil
        }
        guard info.st_flags & UInt32(SF_DATALESS | UF_HIDDEN) == 0,
              (info.st_mode & S_IFMT) == S_IFDIR else { return nil }
        guard let directory = directoryInfo(url) else {
            if errno == EACCES || errno == EPERM { accessDenied += 1 }
            return nil
        }
        return directory
    }

    private static let storeMarkers: Set<String> = ["CURRENT", "LOCK", "LOCKFILE", "INDEX-DIR", "DATA_0", "DATA.MDB"]

    private func managedCache(_ url: URL) -> Bool {
        BrowserStorage.containsCache(url, home: home) || AdvancedStorage.containsCache(url, home: home)
    }

    func permitsMove(from dir: URL, scope: Scope) -> Bool {
        switch scope {
        case .space: return false
        case .downloads: return dir.pathComponents.starts(with: downloadsRoot.pathComponents) && allowed(dir)
        case .duplicates(let root), .files(let root), .similar(let root):
            return dir.pathComponents.starts(with: root.pathComponents) && allowed(dir)
        case .cleanup:
            for kind in [Kind.caches, .logs, .installers] {
                let root = home.appending(path: kind.path, directoryHint: .isDirectory)
                guard dir.pathComponents.starts(with: root.pathComponents) else { continue }
                if kind == .caches && managedCache(dir) { return false }
                if AIStorage.reserved(dir, home: home) || CleanupRules.protects(dir, home: home) { return false }
                var current = dir
                while true {
                    guard readableDirectory(current) != nil, !excluded(current) else { return false }
                    if current.pathComponents == root.pathComponents { return true }
                    if kind == .installers { return false }
                    if kind == .caches && Self.storeMarkers.contains(where: { metadata(current.appending(path: $0)) != nil }) {
                        return false
                    }
                    current.deleteLastPathComponent()
                }
            }
            return false
        }
    }

    private func excluded(_ dir: URL) -> Bool {
        let name = dir.lastPathComponent.lowercased()
        if ["library", "applications", "node_modules", "deriveddata", "vendor", "keychains"].contains(name)
            || name.hasSuffix(".photoslibrary") || name.hasSuffix(".sparsebundle") { return true }
        if metadata(dir.appending(path: ".git")) != nil || errno != ENOENT { return true }
        if !dir.pathExtension.isEmpty {
            return (try? dir.resourceValues(forKeys: [.isPackageKey]).isPackage) != false
        }
        return false
    }

    func walk(_ root: URL, kind: Kind?, report: inout Report, early: SmartCleanup.Category? = nil,
              explorerLimit: Int? = nil,
              rootRead: (Report, [FileItem]) throws -> Void = { _, _ in },
              progress: @Sendable (String, Int) -> Void) throws -> [FileItem] {
        let phase = kind?.rawValue ?? "Reading folder"
        progress(phase, report.examined)
        guard !ignored.contains(root) else { report.ignored += 1; return [] }
        let checkTransfer = kind == nil || kind == .installers
        guard let base = readableDirectory(root, accessDenied: &report.accessDenied), !excluded(root) else {
            report.skip("Couldn’t open \(root.path).")
            return []
        }
        if case .space = report.scope { report.spaceRootStamp = Stamp(base) }
        else if kind == nil { report.folders = [(root, Stamp(base))] }
        var stack = [root]
        var found: [FileItem] = []
        while let dir = stack.popLast() {
            try CarePacing.checkpoint()
            guard let parent = readableDirectory(dir, accessDenied: &report.accessDenied), parent.st_dev == base.st_dev else {
                report.skip("Couldn’t read \(dir.path).")
                continue
            }
            let entries: [URL]
            do {
                entries = try FileManager.default.contentsOfDirectory(
                    at: dir, includingPropertiesForKeys: [], options: .skipsHiddenFiles)
            } catch {
                let code = error as NSError
                if (code.domain == NSCocoaErrorDomain && code.code == NSFileReadNoPermissionError)
                    || (code.domain == NSPOSIXErrorDomain && [Int(EPERM), Int(EACCES)].contains(code.code)) {
                    report.accessDenied += 1
                }
                report.skip("Couldn’t read \(dir.path).")
                continue
            }
            // Avoid taking individual files out of a database or indexed cache.
            if kind == .caches && dir != root && entries.contains(where: {
                Self.storeMarkers.contains($0.lastPathComponent.uppercased())
            }) { continue }
            let partialFolder = checkTransfer && Downloads.hasPartialComponent(dir)
            for url in entries {
                try CarePacing.checkpoint()
                if let explorerLimit, report.examined + report.ignored >= explorerLimit { return found }
                if ignored.contains(url) { report.ignored += 1; continue }
                report.examined += 1
                if report.examined.isMultiple(of: 512) { progress(phase, report.examined) }
                guard let info = metadata(url) else {
                    if errno == EACCES || errno == EPERM { report.accessDenied += 1 }
                    report.skip("Couldn’t inspect \(url.path).")
                    continue
                }
                guard info.st_dev == base.st_dev, info.st_flags & UInt32(SF_DATALESS | UF_HIDDEN) == 0
                else { report.excluded += 1; continue }
                if (info.st_mode & S_IFMT) == S_IFDIR {
                    if kind == .caches && managedCache(url) { continue }
                    if (kind == .caches || kind == .logs) &&
                        (AIStorage.reserved(url, home: home) || (dir == root && CleanupRules.protects(url, home: home))) {
                        report.excluded += 1
                        continue
                    }
                    if explorerLimit != nil, !permitsExplorerFolder(url) {
                        if directoryInfo(url) == nil, errno == EACCES || errno == EPERM {
                            report.accessDenied += 1
                            report.skip("Access denied · \(url.path)")
                        } else { report.excluded += 1 }
                    } else if kind != .installers && !excluded(url) { stack.append(url) }
                    else { report.excluded += 1 }
                } else if let file = FileItem(url, info: info), kind?.accepts(file, at: report.date) != false,
                          !checkTransfer || (!partialFolder && Downloads.completeLeaf(file)) {
                    found.append(file)
                    if let early, found.count.isMultiple(of: SmartCleanup.Section.pageSize) {
                        preview(early, SmartCleanup.Entry.files(Array(found.suffix(SmartCleanup.Section.pageSize))))
                        try CarePacing.checkpoint()
                    }
                } else { report.excluded += 1 }
            }
            if dir == root { try rootRead(report, found) }
        }
        return found
    }
}

public enum ScanError: LocalizedError {
    case unsupportedFolder, changedFolder
    public var errorDescription: String? {
        switch self {
        case .unsupportedFolder:
            "Choose a regular folder inside your home, such as Downloads. Hidden folders, links, packages, code repositories, Library and Applications are excluded."
        case .changedFolder:
            "The Downloads folder changed or became unavailable during the scan. Check the folder and scan again."
        }
    }
}
