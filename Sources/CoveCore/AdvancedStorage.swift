import Darwin
import Foundation

public struct AdvancedStorage: Sendable {
    public enum Kind: String, CaseIterable, Sendable {
        case homebrew = "Homebrew downloads"
        case npm = "npm cache"
        case yarn = "Yarn cache"
        case pnpm = "pnpm metadata"
        case pip = "pip HTTP cache"
        case go = "Go build cache"
        case installer = "Unfinished installers"
        case store = "Shared pnpm store"
        case backup = "iPhone and iPad backups"
        case archive = "Xcode archives"
        case support = "Device support"
        case simulator = "Unavailable simulators"
        case runtime = "Older simulator runtimes"
    }

    public struct Entry: Identifiable, Sendable {
        public let id = UUID()
        public let kind: Kind
        public let name: String
        public let url: URL?
        public let bytes: Int64?
        public let modified: Date?
        public let selection: ToolItem?
    }

    public struct Report: Sendable {
        public internal(set) var entries = [Entry]()
        public internal(set) var skipped = 0
        public internal(set) var simulatorUnavailable = false
    }

    let home: URL
    private let now: @Sendable () -> Date
    private let simulatorData: @Sendable () throws -> Data?

    public init() {
        self.init(home: FileManager.default.homeDirectoryForCurrentUser, simulatorData: Self.simulatorList)
    }

    init(home: URL, now: @escaping @Sendable () -> Date = { .now },
         simulatorData: @escaping @Sendable () throws -> Data? = { nil }) {
        self.home = home
        self.now = now
        self.simulatorData = simulatorData
    }

    // Keep automatic suggestions from taking individual files out of package caches.
    static func containsCache(_ url: URL, home: URL) -> Bool {
        let base = home.appending(path: "Library/Caches").pathComponents
        let parts = url.pathComponents
        guard parts.starts(with: base), parts.count > base.count else { return false }
        return ["homebrew", "yarn", "pnpm", "pip", "go-build"].contains(parts[base.count].lowercased())
    }

    private static let roots = [
        "Library/Caches/Homebrew/downloads", ".npm", "Library/Caches/Yarn", ".yarn/berry/cache",
        "Library/Caches/pnpm", "Library/Caches/pip", "Library/Caches/go-build", "Downloads"
    ]

    // The same allowlist runs at discovery and again before moving a selection.
    private func classify(_ url: URL) -> Kind? {
        let parts = url.pathComponents
        guard url.isFileURL, parts.starts(with: home.pathComponents) else { return nil }
        let parent = parts.dropFirst(home.pathComponents.count).dropLast().joined(separator: "/")
        let name = url.lastPathComponent
        switch parent {
        case "Library/Caches/Homebrew/downloads":
            let lower = name.lowercased()
            guard lower.wholeMatch(of: /[a-f0-9]{64}--.+/) != nil,
                  [".zip", ".dmg", ".pkg", ".tar.gz", ".tar.bz2", ".tar.xz", ".tar.zst", ".tgz"].contains(where: lower.hasSuffix)
            else { return nil }
            return .homebrew
        case ".npm": return name == "_cacache" ? .npm : nil
        case "Library/Caches/Yarn": return name == "v6" ? .yarn : nil
        case ".yarn/berry/cache":
            return name.wholeMatch(of: /[A-Za-z0-9@._+-]+-npm-[A-Za-z0-9._+-]+-[0-9a-f]{8,}(-[0-9a-f]+)?\.zip/) != nil ? .yarn : nil
        case "Library/Caches/pnpm":
            return name.wholeMatch(of: /metadata(-v[0-9]+(\.[0-9]+)*)?/) != nil ? .pnpm : nil
        case "Library/Caches/pip": return ["http", "http-v2"].contains(name) ? .pip : nil
        case "Library/Caches/go-build": return name.wholeMatch(of: /[a-f0-9]{2}/) != nil ? .go : nil
        case "Downloads":
            return !name.hasPrefix(".") && name.lowercased().wholeMatch(of: /.+\.(dmg|pkg|xip)\.(crdownload|part|download|partial)/) != nil ? .installer : nil
        default: return nil
        }
    }

    func safe(_ dir: URL) -> Bool {
        guard dir.pathComponents.starts(with: home.pathComponents), let base = directoryInfo(home) else { return false }
        var current = dir
        while current.pathComponents.count > home.pathComponents.count {
            guard let info = directoryInfo(current), info.st_uid == getuid(), info.st_dev == base.st_dev,
                  info.st_flags & UInt32(SF_DATALESS | UF_IMMUTABLE | SF_IMMUTABLE) == 0,
                  metadata(current.appending(path: ".git")) == nil, errno == ENOENT else { return false }
            current.deleteLastPathComponent()
        }
        return true
    }

    private func children(_ folder: URL, ignored: IgnoreList, report: inout Report) -> [URL] {
        if ignored.contains(folder) { return [] }
        if directoryInfo(folder) == nil, errno == ENOENT { return [] }
        guard safe(folder),
              let entries = try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [])
        else { report.skipped += 1; return [] }
        return entries
    }

    private func cacheLayout(_ url: URL, kind: Kind) -> Bool {
        guard safe(url), let entries = try? FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: []),
              !entries.isEmpty else { return false }
        if kind == .go {
            return entries.allSatisfy {
                !Task.isCancelled && $0.lastPathComponent.hasPrefix(url.lastPathComponent) &&
                $0.lastPathComponent.wholeMatch(of: /[a-f0-9]{64}-[ad]/) != nil && FileItem.capture($0) != nil
            }
        }
        guard entries.allSatisfy({ directoryInfo($0) != nil }) else { return false }
        let names = Set(entries.map(\.lastPathComponent))
        switch kind {
        case .npm:
            return names.isSuperset(of: ["content-v2", "index-v5"]) && names.isSubset(of: ["content-v2", "index-v5", "tmp"])
        case .yarn:
            return entries.allSatisfy {
                if $0.lastPathComponent == ".tmp" {
                    return (try? FileManager.default.contentsOfDirectory(at: $0, includingPropertiesForKeys: []).isEmpty) == true
                }
                return $0.lastPathComponent.hasPrefix("npm-") && directoryInfo($0.appending(path: "node_modules")) != nil
            }
        case .pnpm: return names.isSubset(of: ["registry.npmjs.org", "registry.yarnpkg.com"])
        case .pip: return names.allSatisfy { $0.wholeMatch(of: /[a-f0-9]/) != nil }
        default: return false
        }
    }

    private func candidate(_ url: URL, kind: Kind, info: stat, cutoff: Date) throws -> ToolItem? {
        func oldAndPrivate(_ entry: stat) -> Bool {
            let type = entry.st_mode & S_IFMT
            return entry.st_uid == getuid() && (type == S_IFDIR || (type == S_IFREG && entry.st_nlink == 1))
                && entry.st_birthtimespec.tv_sec > 0
                && Double(max(entry.st_birthtimespec.tv_sec, entry.st_ctimespec.tv_sec, entry.st_mtimespec.tv_sec)) < cutoff.timeIntervalSince1970
        }
        guard oldAndPrivate(info), info.st_dev == directoryInfo(home)?.st_dev,
              FileManager.default.isDeletableFile(atPath: url.path) else { return nil }
        let label: String
        if kind == .homebrew || kind == .installer || (kind == .yarn && url.pathExtension == "zip") {
            guard FileItem.eligible(info) else { return nil }
            label = url.lastPathComponent
        } else {
            guard cacheLayout(url, kind: kind) else { return nil }
            label = "\(kind.rawValue) · \(url.lastPathComponent)"
        }
        guard let item = try ToolItem.capture(url, label: label, accepting: oldAndPrivate), (item.bytes ?? 0) > 0,
              let end = metadata(url), Stamp(info) == Stamp(end) else { return nil }
        return item
    }

    public func scan(ignoring ignored: IgnoreList = .init()) throws -> Report {
        var report = Report()
        let cutoff = now().addingTimeInterval(-30 * 86_400)
        for path in Self.roots {
            try Task.checkCancellation()
            let root = home.appending(path: path, directoryHint: .isDirectory)
            for url in children(root, ignored: ignored, report: &report) {
                try Task.checkCancellation()
                guard !ignored.overlaps(url), let kind = classify(url), let info = metadata(url),
                      let item = try candidate(url, kind: kind, info: info, cutoff: cutoff) else { continue }
                report.entries.append(Entry(kind: kind, name: item.label, url: url, bytes: item.bytes,
                                            modified: item.modified, selection: item))
            }
        }
        try managedFolders(ignored: ignored, report: &report)
        try Task.checkCancellation()
        do {
            if let data = try simulatorData() {
                try simulators(data, ignoring: ignored, report: &report)
            } else { report.simulatorUnavailable = true }
        } catch { report.simulatorUnavailable = true }
        try Task.checkCancellation()
        report.entries.sort { ($0.bytes ?? 0) > ($1.bytes ?? 0) }
        return report
    }

    private func managedFolders(ignored: IgnoreList, report: inout Report) throws {
        let roots: [(String, Kind)] = [
            ("Library/Application Support/MobileSync/Backup", .backup),
            ("Library/Developer/Xcode/Archives", .archive),
            ("Library/Developer/Xcode/iOS DeviceSupport", .support),
            ("Library/Developer/Xcode/watchOS DeviceSupport", .support),
            ("Library/Developer/Xcode/tvOS DeviceSupport", .support),
            ("Library/pnpm", .store), (".local/share/pnpm", .store)
        ]
        for (path, kind) in roots {
            let root = home.appending(path: path, directoryHint: .isDirectory)
            var folders = children(root, ignored: ignored, report: &report)
            if kind == .archive {
                let days = folders
                folders = []
                for day in days where day.lastPathComponent.wholeMatch(of: /[0-9]{4}-[0-9]{2}-[0-9]{2}/) != nil {
                    try Task.checkCancellation()
                    folders += children(day, ignored: ignored, report: &report).filter { $0.pathExtension == "xcarchive" }
                }
            }
            for dir in folders {
                try Task.checkCancellation()
                guard !ignored.overlaps(dir), !dir.lastPathComponent.hasPrefix("."),
                      kind != .store || dir.lastPathComponent == "store",
                      safe(dir), let info = directoryInfo(dir) else { continue }
                if kind == .backup, FileItem.capture(dir.appending(path: "Manifest.plist")) == nil { continue }
                let name: String = switch kind {
                case .backup: "Device backup · …\(dir.lastPathComponent.suffix(6))"
                case .support: "\(root.lastPathComponent) · \(dir.lastPathComponent)"
                case .archive: dir.deletingPathExtension().lastPathComponent
                default: "pnpm store"
                }
                report.entries.append(Entry(kind: kind, name: name, url: dir, bytes: try ToolItem.allocatedSize(dir),
                    modified: Date(timeIntervalSince1970: Double(info.st_mtimespec.tv_sec)), selection: nil))
            }
        }
    }

    public func clean(_ items: [ToolItem], ignoring ignored: IgnoreList) -> [ToolReceipt] {
        clean(items, ignoring: ignored) { url, file in
            if file { return try TrashRecovery.trash(url) }
            try FileManager.default.trashItem(at: url, resultingItemURL: nil)
            return nil
        }
    }

    func clean(_ items: [ToolItem], ignoring ignored: IgnoreList,
               move: (URL, Bool) throws -> TrashRecovery?) -> [ToolReceipt] {
        let cutoff = now().addingTimeInterval(-30 * 86_400)
        return items.map { item in
            let url = item.url
            let failure = ToolReceipt(item: item, failure: "Changed, protected or in use. Finish downloads and builds, then rescan.")
            let parent = url.deletingLastPathComponent()
            guard !Task.isCancelled, let kind = classify(url), !ignored.overlaps(url), safe(parent),
                  let info = metadata(url) else { return failure }
            let file = info.st_mode & S_IFMT == S_IFREG
            guard directoryIsIdle(url, regularFile: file), safe(parent),
                  (try? candidate(url, kind: kind, info: info, cutoff: cutoff)) == item else { return failure }
            do {
                // Hidden global caches such as ~/.yarn do not qualify for persistent Put Back.
                let recovery = try move(url, file).flatMap { TrashRecovery.reopen($0.ticket, path: url.path, home: home) }
                return ToolReceipt(item: item, failure: nil, recovery: recovery)
            } catch { return ToolReceipt(item: item, failure: error.localizedDescription) }
        }
    }
}
