import AppKit
import Darwin
import Foundation

public struct AdvancedStorage: Sendable {
    public enum Kind: String, CaseIterable, Sendable {
        case homebrew = "Homebrew downloads"
        case npm = "npm cache"
        case npmLog = "npm debug logs"
        case yarn = "Yarn cache"
        case pnpm = "pnpm metadata"
        case pip = "pip HTTP cache"
        case go = "Go build cache"
        case cargo = "Cargo crate downloads"
        case gradle = "Gradle build cache"
        case partial = "Temporary package downloads"
        case diagnostics = "Crash and hang reports"
        case app = "Desktop app caches"
        case installer = "Unfinished installers"
        case preference = "Possible damaged preferences"
        case unregistered = "Possible obsolete app data"
        case store = "Shared pnpm store"
        case backup = "iPhone and iPad backups"
        case archive = "Xcode archives"
        case support = "Device support"
        case simulator = "Unavailable simulators"
        case inactive = "Simulators last booted over 90 days ago"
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

    public struct AppGroup: Identifiable, Sendable {
        public let id: String
        public let entries: [Entry]
        public var bytes: Int64 { entries.reduce(0) { $0 + ($1.bytes ?? 0) } }
        public var urls: Set<URL> { Set(entries.compactMap { $0.selection?.url }) }
        public var verified: Bool { entries.allSatisfy { $0.selection?.cacheProof != nil } }
    }

    public struct CacheIssue: Identifiable, Sendable {
        public enum State: String, Sendable { case running = "Running", protected = "Protected", unavailable = "Unavailable" }
        public let id: URL
        public let app, label: String
        public let state: State
        public let reason: String
        public let bytes: Int64?
    }

    public struct Report: Sendable {
        public internal(set) var observations = [CacheHistory]()
        public internal(set) var cacheIssues = [CacheIssue]()
        public var applications: [AppGroup] {
            Dictionary(grouping: entries.filter { $0.kind == .app && $0.selection != nil },
                       by: { String($0.name.prefix { $0 != "·" }).trimmingCharacters(in: .whitespaces) })
                .map { AppGroup(id: $0.key, entries: $0.value) }
                .sorted { $0.bytes == $1.bytes ? $0.id < $1.id : $0.bytes > $1.bytes }
        }
        public internal(set) var entries = [Entry]()
        public internal(set) var skipped = 0
        public internal(set) var simulatorUnavailable = false
    }

    let home: URL
    let now: @Sendable () -> Date
    private let registered: @Sendable (String) -> Bool
    private let simulatorData: @Sendable () throws -> Data?

    public init() {
        self.init(home: FileManager.default.homeDirectoryForCurrentUser,
                  registered: { NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0) != nil },
                  simulatorData: Self.simulatorList)
    }

    init(home: URL, now: @escaping @Sendable () -> Date = { .now },
         registered: @escaping @Sendable (String) -> Bool = { _ in true },
         simulatorData: @escaping @Sendable () throws -> Data? = { nil }) {
        self.home = home
        self.now = now
        self.registered = registered
        self.simulatorData = simulatorData
    }

    // Keep automatic suggestions from taking individual files out of package caches.
    static func containsCache(_ url: URL, home: URL) -> Bool {
        let base = home.appending(path: "Library/Caches").pathComponents
        let parts = url.pathComponents
        guard parts.starts(with: base), parts.count > base.count else { return false }
        return CleanupRules.cacheFolders.contains(parts[base.count].lowercased())
    }

    // Reuse the assistant cache validator for the same generated Electron layouts.
    var desktopCaches: [AIStorage.AssistantCache] {
        CleanupRules.desktopApps.flatMap { $0.caches(in: home) }
    }

    private var signedCaches: [AIStorage.AssistantCache] {
        CleanupRules.managerApps.flatMap { $0.caches(in: home) }
    }

    private func verifiedCache(_ cache: AIStorage.AssistantCache, ignoring ignored: IgnoreList,
                               isRunning: (String) -> Bool) throws -> (ToolItem, InstalledApp)? {
        guard var item = try desktopCache(cache, isRunning: isRunning) else { return nil }
        let bin = home.appending(path: ".Trash", directoryHint: .isDirectory)
        guard let trash = directoryInfo(bin), trash.st_uid == getuid(), trash.st_mode & 0o022 == 0,
              trash.st_dev == item.rootStamp?.device, FileManager.default.isWritableFile(atPath: bin.path) else { return nil }
        let apps = AppRecovery.inventory(home)
        let matches = try apps.scan(in: Array(Set(apps.roots)), ignoring: ignored).apps.filter { $0.bundleID == cache.bundle }
        guard matches.count == 1, let installed = matches.first, !ignored.overlaps(installed.url) else { return nil }
        let app = try apps.prepare(installed, ignoring: ignored)
        guard app.blocked == nil, !app.sharedData, let owner = app.recoveryOwner,
              app.recoveryPaths.contains(item.url), let parents = app.cacheParents[item.url],
              !cache.running(isRunning), item.isCurrent() else { return nil }
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        item.cacheProof = try encoder.encode(owner) + encoder.encode(parents.support) + encoder.encode(parents.parent)
        return (item, app)
    }

    public func recheck(_ folder: String, in previous: Report, ignoring ignored: IgnoreList, records: [ActivityRecord] = [],
                        isRunning: @Sendable (String) -> Bool) throws -> Report {
        guard let rule = CleanupRules.managerApps.first(where: { $0.folder == folder }) else {
            throw CocoaError(.fileReadNoPermission)
        }
        var report = previous
        report.observations.removeAll { $0.app == folder }
        report.observations += try cacheHistory(records, ignoring: ignored, isRunning: isRunning, folder: folder)
        let urls = Set(rule.caches(in: home).map(\.url))
        report.entries.removeAll { $0.kind == .app && $0.url.map(urls.contains) == true }
        report.cacheIssues.removeAll { $0.app == folder }
        try inspect(rule, ignoring: ignored, isRunning: isRunning, report: &report)
        return report
    }

    private func inspect(_ rule: CleanupRules.DesktopApp, ignoring ignored: IgnoreList,
                         isRunning: (String) -> Bool, report: inout Report) throws {
        for cache in rule.caches(in: home) where !ignored.overlaps(cache.url) {
            try Task.checkCancellation()
            let info = metadata(cache.url)
            if info == nil && errno == ENOENT { continue }
            func issue(_ state: CacheIssue.State, _ reason: String, _ bytes: Int64? = nil) {
                report.cacheIssues.append(CacheIssue(id: cache.url, app: rule.folder, label: cache.label,
                                                     state: state, reason: reason, bytes: bytes))
            }
            if info == nil {
                issue(.unavailable, "Cannot read this location.")
            } else if cache.running(isRunning) {
                issue(.running, "Quit the app and its helpers, then recheck.")
            } else if let (item, _) = try? verifiedCache(cache, ignoring: ignored, isRunning: isRunning) {
                report.entries.append(Entry(kind: .app, name: item.label, url: item.url, bytes: item.bytes,
                                            modified: item.modified, selection: item))
            } else if let item = try? desktopCache(cache, isRunning: isRunning) {
                issue(.protected, "Could not verify a unique signed owner and safe recovery destination.", item.bytes)
            } else {
                issue(.protected, "Recent or unrecognized contents, unsafe path or missing cache markers.")
            }
            try Task.checkCancellation()
        }
    }

    // Preserve recognition of older receipts without allowing unsigned new moves.
    func desktopCache(at url: URL) -> AIStorage.AssistantCache? {
        desktopCaches.first { $0.url == url }
    }

    func desktopCache(_ cache: AIStorage.AssistantCache, isRunning: (String) -> Bool) throws -> ToolItem? {
        let marker = cache.url.lastPathComponent == "GPUCache" ? "data_0" : "index-dir/the-real-index"
        guard !cache.running(isRunning), safe(cache.url), FileItem.capture(cache.url.appending(path: marker)) != nil,
              AppRecovery.inventory(home).cacheSupport(cache.url, contentsAt: cache.url, id: cache.bundle) != nil,
              let item = try AIStorage(home: home, now: now).inspectCache(cache), !cache.running(isRunning) else { return nil }
        return item
    }

    private static func cargoRegistry(_ name: String) -> Bool {
        name.wholeMatch(of: /(index\.crates\.io|github\.com)-[0-9a-f]{16}/) != nil
    }

    // The same allowlist runs at discovery and again before moving a selection.
    private func classify(_ url: URL) -> Kind? {
        let parts = url.pathComponents
        guard url.isFileURL, parts.starts(with: home.pathComponents) else { return nil }
        let parent = parts.dropFirst(home.pathComponents.count).dropLast().joined(separator: "/")
        let name = url.lastPathComponent
        if let rules = CleanupRules.byRoot[parent] {
            return rules.first(where: { $0.matches(name) })?.kind
        }
        let registry = url.deletingLastPathComponent()
        guard registry.deletingLastPathComponent().pathComponents == home.appending(path: ".cargo/registry/cache").pathComponents,
              Self.cargoRegistry(registry.lastPathComponent),
              name.wholeMatch(of: /[a-zA-Z0-9_-]+-[0-9]+\.[0-9]+\.[0-9]+([-+][a-zA-Z0-9._+-]+)?\.crate/) != nil
        else { return nil }
        return .cargo
    }

    func safe(_ dir: URL, privateFolders: Bool = false) -> Bool {
        guard dir.pathComponents.starts(with: home.pathComponents), let base = directoryInfo(home) else { return false }
        var current = dir
        while current.pathComponents.count > home.pathComponents.count {
            guard let info = directoryInfo(current), info.st_uid == getuid(), info.st_dev == base.st_dev,
                  !privateFolders || info.st_mode & 0o022 == 0,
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
        if [.homebrew, .installer, .gradle, .partial, .cargo, .diagnostics, .npmLog].contains(kind)
            || (kind == .yarn && url.pathExtension == "zip") {
            guard FileItem.eligible(info), info.st_mode & 0o111 == 0 else { return nil }
            label = url.lastPathComponent
        } else {
            guard cacheLayout(url, kind: kind) else { return nil }
            label = "\(kind.rawValue) · \(url.lastPathComponent)"
        }
        guard let item = try ToolItem.capture(url, label: label, accepting: { _, entry in oldAndPrivate(entry) }), (item.bytes ?? 0) > 0,
              let end = metadata(url), Stamp(info) == Stamp(end) else { return nil }
        return item
    }

    func retryCandidate(_ url: URL, ignoring ignored: IgnoreList = .init(), isRunning: (String) -> Bool) throws -> ToolItem? {
        guard safe(url.deletingLastPathComponent()), let info = metadata(url) else { return nil }
        if let kind = classify(url) {
            return try candidate(url, kind: kind, info: info, cutoff: now().addingTimeInterval(-30 * 86_400))
        }
        if let cache = signedCaches.first(where: { $0.url == url }) {
            return try verifiedCache(cache, ignoring: ignored, isRunning: isRunning)?.0
        }
        return nil
    }

    public func scan(ignoring ignored: IgnoreList = .init(), includeManaged: Bool = true, includeDownloads: Bool = true, records: [ActivityRecord] = [],
                     isRunning: @Sendable (String) -> Bool = { _ in true }) throws -> Report {
        var report = Report()
        report.observations = try cacheHistory(records, ignoring: ignored, isRunning: isRunning)
        let cutoff = now().addingTimeInterval(-30 * 86_400)
        let cache = home.appending(path: ".cargo/registry/cache", directoryHint: .isDirectory)
        var roots = CleanupRules.byRoot.keys.sorted().filter { includeDownloads || $0 != "Downloads" }
            .map { home.appending(path: $0, directoryHint: .isDirectory) }
        roots += children(cache, ignored: ignored, report: &report).filter { Self.cargoRegistry($0.lastPathComponent) }
        for root in roots {
            try Task.checkCancellation()
            for url in children(root, ignored: ignored, report: &report) {
                try Task.checkCancellation()
                guard !ignored.overlaps(url), let kind = classify(url), let info = metadata(url),
                      let item = try candidate(url, kind: kind, info: info, cutoff: cutoff) else { continue }
                report.entries.append(Entry(kind: kind, name: item.label, url: url, bytes: item.bytes,
                                            modified: item.modified, selection: item))
            }
        }
        for rule in CleanupRules.managerApps {
            try inspect(rule, ignoring: ignored, isRunning: isRunning, report: &report)
        }
        try Task.checkCancellation()
        if includeManaged {
            try inspectPreferences(ignored: ignored, cutoff: cutoff, isRunning: isRunning, report: &report)
            try managedFolders(ignored: ignored, report: &report)
            try Task.checkCancellation()
            do {
                if let data = try simulatorData() {
                    try simulators(data, ignoring: ignored, report: &report)
                } else { report.simulatorUnavailable = true }
            } catch { report.simulatorUnavailable = true }
        }
        try Task.checkCancellation()
        report.entries.sort { ($0.bytes ?? 0) > ($1.bytes ?? 0) }
        return report
    }

    // Only inspect the catalog's exact third-party preference names. No preference values leave this method.
    private func inspectPreferences(ignored: IgnoreList, cutoff: Date, isRunning: (String) -> Bool,
                                    report: inout Report) throws {
        let root = home.appending(path: "Library/Preferences", directoryHint: .isDirectory)
        guard !ignored.contains(root) else { return }
        guard safe(root) else {
            if errno != ENOENT { report.skipped += 1 }
            return
        }
        for app in CleanupRules.desktopApps {
            try Task.checkCancellation()
            let url = root.appending(component: app.bundle + ".plist", directoryHint: .notDirectory)
            guard !ignored.overlaps(url), let file = FileItem.capture(url), file.size <= 1_048_576,
                  file.modified < cutoff, !isRunning(app.bundle) else { continue }
            guard let data = try? Duplicates.withFile(file, { handle, _ in try handle.read(upToCount: Int(file.size)) }),
                  data.count == file.size else { report.skipped += 1; continue }
            let kind: Kind
            if (try? PropertyListSerialization.propertyList(from: data, format: nil)) == nil {
                kind = .preference
            } else {
                guard !registered(app.bundle) else { continue }
                kind = .unregistered
            }
            guard file.isCurrent(), !isRunning(app.bundle) else { continue }
            report.entries.append(Entry(kind: kind, name: "\(app.folder) · Preferences", url: url,
                                        bytes: file.allocated, modified: file.modified, selection: nil))
        }
    }

    private func backupDate(_ dir: URL) -> Date? {
        struct Info: Decodable {
            let date: Date
            enum CodingKeys: String, CodingKey { case date = "Last Backup Date" }
        }
        guard let file = FileItem.capture(dir.appending(path: "Info.plist")), file.size <= 2_097_152,
              let data = try? Duplicates.withFile(file, { handle, _ in try handle.read(upToCount: Int(file.size)) }),
              let info = try? PropertyListDecoder().decode(Info.self, from: data),
              info.date <= now(), info.date.timeIntervalSince1970 > 0 else { return nil }
        return info.date
    }

    private func managedFolders(ignored: IgnoreList, report: inout Report) throws {
        let roots: [(String, Kind)] = [
            ("Library/Application Support/MobileSync/Backup", .backup),
            ("Library/Developer/Xcode/Archives", .archive),
            ("Library/Developer/Xcode/iOS DeviceSupport", .support),
            ("Library/Developer/Xcode/watchOS DeviceSupport", .support),
            ("Library/Developer/Xcode/tvOS DeviceSupport", .support),
            ("Library/Developer/Xcode/visionOS DeviceSupport", .support),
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
                let modified = kind == .backup ? backupDate(dir) : Date(timeIntervalSince1970: Double(info.st_mtimespec.tv_sec))
                let name: String = switch kind {
                case .backup:
                    (modified.map { now().timeIntervalSince($0) > 90 * 86_400 } == true ? "Backup over 90 days old" : "Device backup")
                        + " · …\(dir.lastPathComponent.suffix(6))"
                case .support: "\(root.lastPathComponent) · \(dir.lastPathComponent)"
                case .archive: dir.deletingPathExtension().lastPathComponent
                default: "pnpm store"
                }
                report.entries.append(Entry(kind: kind, name: name, url: dir, bytes: try ToolItem.allocatedSize(dir),
                    modified: modified, selection: nil))
            }
        }
    }

    public func clean(_ items: [ToolItem], ignoring ignored: IgnoreList,
                      isRunning: @Sendable (String) -> Bool = { _ in true }) -> [ToolReceipt] {
        clean(items, ignoring: ignored, isRunning: isRunning, moveFile: TrashRecovery.trash, moveFolder: TrashRecovery.moveToTrash)
    }

    func clean(_ items: [ToolItem], ignoring ignored: IgnoreList, isRunning: (String) -> Bool = { _ in true },
               moveFile: (URL) throws -> TrashRecovery?, moveFolder: (URL) throws -> URL?) -> [ToolReceipt] {
        let cutoff = now().addingTimeInterval(-30 * 86_400)
        return items.map { item in
            let url = item.url
            let failure = ToolReceipt(item: item, failure: "Changed, protected or in use. Finish downloads and builds, then rescan.")
            let parent = url.deletingLastPathComponent()
            guard !Task.isCancelled, !ignored.overlaps(url), safe(parent),
                  let info = metadata(url) else { return failure }
            let file = info.st_mode & S_IFMT == S_IFREG
            let kind = classify(url)
            do {
                if let cache = signedCaches.first(where: { $0.url == url }) {
                    guard !file, item.cacheProof != nil,
                          try verifiedCache(cache, ignoring: ignored, isRunning: isRunning)?.0 == item else { return failure }
                    try FileUseChecks.requireIdle(url)
                    guard let (fresh, app) = try verifiedCache(cache, ignoring: ignored, isRunning: isRunning),
                          fresh == item, let owner = app.recoveryOwner else { return failure }
                    var raw = item
                    raw.cacheProof = nil
                    let recovery = try TrashRecovery.recordAppItem(raw, app: app, home: home, validateApp: {
                        (try? owner.matches(app.url, home: home)) == true && !cache.running(isRunning)
                    }, move: { target in
                        try FileUseChecks.requireIdle(target)
                        try FileUseChecks.checkCancellation()
                        guard raw.isCurrent(), !cache.running(isRunning) else { throw CocoaError(.fileReadUnknown) }
                        return try moveFolder(target)
                    })
                    return ToolReceipt(item: item, failure: nil, recovery: recovery)
                }
                guard let kind else { return failure }
                try FileUseChecks.requireIdle(url, regularFile: file)
                guard safe(parent), (try? candidate(url, kind: kind, info: info, cutoff: cutoff)) == item else { return failure }
                try FileUseChecks.checkCancellation()
                let recovery: TrashRecovery?
                if file {
                    // Hidden global caches such as ~/.yarn do not qualify for persistent Put Back.
                    recovery = try moveFile(url).flatMap { TrashRecovery.reopen($0.ticket, path: url.path, home: home) }
                } else {
                    try CleanupJournal.current?.prepareFolder(item)
                    _ = try moveFolder(url)
                    recovery = nil
                }
                return ToolReceipt(item: item, failure: nil, recovery: recovery)
            } catch let reason as FileUseFailure {
                return .held(item, reason)
            } catch { return ToolReceipt(item: item, failure: error.localizedDescription) }
        }
    }
}
