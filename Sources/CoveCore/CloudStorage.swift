import Darwin
import Foundation

public struct CloudFile: Identifiable, Hashable, Sendable, Codable {
    public enum Status: Sendable, Codable { case downloaded, cloudOnly, uncertain }
    public var id: URL { url }
    public let url: URL
    public let account: CloudAccount
    public var provider: CloudProvider { account.provider }
    public let size: Int64
    public let allocated: Int64
    public let modified: Date
    public let status: Status
    public let pinned: Bool
    public let complete: Bool
    public var suggested: Bool {
        complete && !pinned && allocated > 0 && (canRelease || provider != .iCloud)
    }
    public var canRelease: Bool { provider == .iCloud && status == .downloaded && complete && !pinned && allocated > 0 }
    let stamp: Stamp
}

public struct CloudReceipt: Sendable {
    public let file: CloudFile
    public let failure: String?
}

public struct CloudStorage: Sendable {
    public let root: URL
    private let providers: URL?
    private let pinned: @Sendable (URL) -> Bool
    private let status: @Sendable (URL) throws -> CloudFile.Status
    private let evict: @Sendable (URL) throws -> Void

    public init() {
        let library = FileManager.default.homeDirectoryForCurrentUser.appending(path: "Library", directoryHint: .isDirectory)
        self.init(root: library.appending(path: "Mobile Documents/com~apple~CloudDocs", directoryHint: .isDirectory),
            providers: library.appending(path: "CloudStorage", directoryHint: .isDirectory),
            status: Self.syncStatus, evict: { url in
                try FileManager.default.evictUbiquitousItem(at: url)
                let fresh = URL(fileURLWithPath: url.path, isDirectory: false)
                let values = try? fresh.resourceValues(forKeys: [.isUbiquitousItemKey, .ubiquitousItemDownloadingStatusKey])
                guard values?.isUbiquitousItem == true, values?.ubiquitousItemDownloadingStatus == .notDownloaded else {
                    throw CloudError.unconfirmed
                }
            })
    }

    init(root: URL, providers: URL? = nil, pinned: @escaping @Sendable (URL) -> Bool = CloudStorage.hasPin,
         status: @escaping @Sendable (URL) throws -> CloudFile.Status,
         evict: @escaping @Sendable (URL) throws -> Void) {
        self.root = root
        self.providers = providers
        self.pinned = pinned
        self.status = status
        self.evict = evict
    }

    enum CloudError: LocalizedError {
        case unavailable, unconfirmed, unsafeRead, changed
        var errorDescription: String? {
            switch self {
            case .changed: "A download changed, is protected or overlaps another plan. Refresh the inventory and select again."
            case .unavailable:
                "Choose a readable folder in iCloud Drive, Google Drive, Dropbox or OneDrive. Check Finder for access. Linked, protected and online-only folders are excluded."
            case .unconfirmed:
                "macOS hasn’t confirmed this file is cloud-only. Check Finder and scan again."
            case .unsafeRead:
                "Couldn’t disable cloud downloads for this comparison. You can still scan file details."
            }
        }
    }

    // Finder can pin an enclosing folder. Treat observed pin markers and unreadable attributes as vetoes.
    private static func hasPin(_ url: URL) -> Bool {
        url.withUnsafeFileSystemRepresentation { path in
            guard let path else { return true }
            for key in ["com.apple.fileprovider.pinned", "com.apple.fileprovider.pinned#PX"] {
                if getxattr(path, key, nil, 0, 0, XATTR_NOFOLLOW) >= 0 || errno != ENOATTR { return true }
            }
            return false
        }
    }

    static func syncStatus(_ url: URL) throws -> CloudFile.Status {
        var keys: Set<URLResourceKey> = [
            .isUbiquitousItemKey, .isPurgeableKey, .ubiquitousItemDownloadingStatusKey,
            .ubiquitousItemIsUploadedKey, .ubiquitousItemIsUploadingKey, .ubiquitousItemIsDownloadingKey,
            .ubiquitousItemHasUnresolvedConflictsKey, .ubiquitousItemIsExcludedFromSyncKey,
            .ubiquitousItemIsSharedKey, .ubiquitousItemDownloadingErrorKey, .ubiquitousItemUploadingErrorKey
        ]
        #if compiler(>=6.2)
        if #available(macOS 26, *) { keys.insert(.ubiquitousItemIsSyncPausedKey) }
        #endif
        // URL resource values can be cached on the URL returned by directory enumeration.
        let fresh = URL(fileURLWithPath: url.path, isDirectory: false)
        let values = try fresh.resourceValues(forKeys: keys)
        #if compiler(>=6.2)
        if #available(macOS 26, *), values.ubiquitousItemIsSyncPaused == true { return .uncertain }
        #endif
        guard values.isUbiquitousItem == true, values.ubiquitousItemIsExcludedFromSync != true,
              values.ubiquitousItemIsDownloading == false, values.ubiquitousItemIsUploading == false,
              values.ubiquitousItemHasUnresolvedConflicts == false,
              values.ubiquitousItemDownloadingError == nil, values.ubiquitousItemUploadingError == nil
        else { return .uncertain }
        if values.ubiquitousItemDownloadingStatus == .notDownloaded { return .cloudOnly }
        guard values.ubiquitousItemDownloadingStatus == .current, values.ubiquitousItemIsUploaded == true,
              values.isPurgeable == true, values.ubiquitousItemIsShared == false else { return .uncertain }
        return .downloaded
    }

    func safeFolder(_ folder: URL, under root: URL) -> dev_t? {
        guard folder.isFileURL, (folder.host() ?? "").isEmpty, folder.query() == nil, folder.fragment() == nil,
              folder.pathComponents.starts(with: root.pathComponents), !folder.pathComponents.contains(".."),
              let base = metadata(root) else { return nil }
        var dir = root
        var remaining = folder.pathComponents.dropFirst(root.pathComponents.count)
        while true {
            let name = dir.lastPathComponent.lowercased()
            guard !name.hasPrefix("."), !["library", "applications", "node_modules", "deriveddata", "vendor"].contains(name),
                  let info = metadata(dir), info.st_dev == base.st_dev, info.st_uid == getuid(),
                  info.st_flags & UInt32(SF_DATALESS | UF_HIDDEN | UF_IMMUTABLE | SF_IMMUTABLE) == 0,
                  let opened = directoryInfo(dir), Stamp(opened) == Stamp(info),
                  !pinned(dir), metadata(dir.appending(path: ".git")) == nil, errno == ENOENT else { return nil }
            if !dir.pathExtension.isEmpty, (try? dir.resourceValues(forKeys: [.isPackageKey]).isPackage) != false {
                return nil
            }
            guard let next = remaining.popFirst() else { return base.st_dev }
            dir.append(component: next, directoryHint: .isDirectory)
        }
    }

    func inspect(_ url: URL, info: stat, account: CloudAccount) -> CloudFile? {
        guard info.st_mode & S_IFMT == S_IFREG, info.st_size > 0, info.st_uid == getuid(),
              info.st_blocks >= 0, info.st_blocks <= Int64.max / 512,
              info.st_nlink == 1, info.st_flags & UInt32(UF_HIDDEN | UF_IMMUTABLE | SF_IMMUTABLE) == 0,
              !url.lastPathComponent.hasPrefix(".") else { return nil }
        // The iCloud sync API cannot establish upload or pin state for other providers.
        var state: CloudFile.Status = .uncertain
        if info.st_flags & UInt32(SF_DATALESS) != 0 { state = .cloudOnly }
        else if account.provider == .iCloud { state = (try? status(url)) ?? .uncertain }
        let complete = state != .cloudOnly && FileItem(url, info: info).map(Downloads.isComplete) == true
        let pinned = state != .cloudOnly && pinned(url)
        if state == .downloaded, !complete || info.st_blocks == 0 || pinned {
            state = .uncertain
        }
        guard let current = metadata(url), Stamp(current) == Stamp(info) else { return nil }
        return CloudFile(url: url, account: account, size: info.st_size,
                         allocated: state == .cloudOnly ? 0 : info.st_blocks * 512,
                         modified: Date(timeIntervalSince1970: Double(info.st_mtimespec.tv_sec)),
                         status: state, pinned: pinned, complete: complete, stamp: Stamp(info))
    }

    func locations(_ folder: URL?, ignoring ignored: IgnoreList, skipped: inout Int) throws -> [(URL, CloudProvider)] {
        if let folder {
            if folder.pathComponents.starts(with: root.pathComponents) { return [(root, .iCloud)] }
            guard let providers, folder.pathComponents.starts(with: providers.pathComponents),
                  let name = folder.pathComponents.dropFirst(providers.pathComponents.count).first,
                  let provider = CloudProvider.client(name) else { throw CloudError.unavailable }
            return [(providers.appending(component: name, directoryHint: .isDirectory), provider)]
        }
        var found = [(URL, CloudProvider)]()
        if !ignored.contains(root) {
            if metadata(root) != nil { found.append((root, .iCloud)) }
            else if errno != ENOENT { skipped += 1 }
        }
        guard let providers, !ignored.contains(providers) else { return found }
        guard let info = metadata(providers) else {
            if errno != ENOENT { skipped += 1 }
            return found
        }
        guard info.st_uid == getuid(), info.st_flags & UInt32(SF_DATALESS) == 0,
              let opened = directoryInfo(providers), Stamp(opened) == Stamp(info),
              let clients = try? FileManager.default.contentsOfDirectory(
                  at: providers, includingPropertiesForKeys: [], options: .skipsHiddenFiles) else {
            skipped += 1
            return found
        }
        for url in clients where !ignored.contains(url) {
            if let provider = CloudProvider.client(url.lastPathComponent) { found.append((url, provider)) }
        }
        return found
    }

    public func scan(_ folder: URL? = nil, ignoring ignored: IgnoreList = .init(),
                     progress: @Sendable (String, Int) -> Void = { _, _ in }) throws -> CloudReport {
        try scan(folder, ignoring: ignored, goalDevice: nil, progress: progress)
    }

    /// Review cloud downloads separately from the Trash plan. Only iCloud contributes
    /// eligible bytes. Other providers have no verifiable upload state here.
    public func scanForGoal(_ goal: CleanupGoal, home: URL, cleanup: SmartCleanup?, selected: Set<URL>,
                            ignoring rules: IgnoreList, progress: @Sendable (String, Int) -> Void = { _, _ in }) throws -> CloudReport {
        guard let device = directoryInfo(home)?.st_dev else { throw CloudError.unavailable }
        let excluded = try recoveryRules(rules, cleanup: cleanup, selected: selected)
        var report = try scan(nil, ignoring: excluded, goalDevice: device, progress: progress)
        report.goalStart = goal.start.date
        return report
    }

    private func recoveryRules(_ rules: IgnoreList, cleanup: SmartCleanup?, selected: Set<URL>) throws -> IgnoreList {
        var excluded = rules
        for url in selected { excluded.insert(url) }
        for section in cleanup?.sections ?? [] {
            for item in section.items {
                try CarePacing.checkpoint()
                excluded.insert(item.url)
                if let keeper = item.keeper { excluded.insert(keeper.url) }
            }
        }
        return excluded
    }

    /// Rebuild the review from live metadata only. An inventory match grants no authority to evict.
    public func reviewDownloads(_ files: [CloudFile], home: URL, goal: CleanupGoal?, cleanup: SmartCleanup?,
                                selected: Set<URL>, ignoring rules: IgnoreList) throws -> CloudReport {
        guard (1...100).contains(files.count), Set(files.map(\.url)).count == files.count,
              let device = directoryInfo(home)?.st_dev else { throw CloudError.unavailable }
        let excluded = try recoveryRules(rules, cleanup: cleanup, selected: selected)
        var total = CloudTotals()
        let account = CloudAccount(root: root, provider: .iCloud)
        for file in files {
            try CarePacing.checkpoint()
            guard file.account == account, file.canRelease, !excluded.contains(file.url),
                  safeFolder(file.url.deletingLastPathComponent(), under: root) == device,
                  let info = metadata(file.url), info.st_dev == device, Stamp(info) == file.stamp,
                  inspect(file.url, info: info, account: account) == file else { throw CloudError.changed }
            total.add(file)
        }
        var report = CloudReport(folder: root, files: files, skipped: 0, providers: [.iCloud: total],
                                 accounts: [account: total], total: total, possibleCopies: [])
        report.goalStart = goal?.start.date
        return report
    }

    private func scan(_ folder: URL?, ignoring ignored: IgnoreList, goalDevice: dev_t?,
                      progress: @Sendable (String, Int) -> Void) throws -> CloudReport {
        try CarePacing.checkpoint()
        let policy = IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES
        let previous = getiopolicy_np(policy, IOPOL_SCOPE_THREAD)
        guard previous >= 0, setiopolicy_np(policy, IOPOL_SCOPE_THREAD, IOPOL_MATERIALIZE_DATALESS_FILES_OFF) == 0
        else { throw CloudError.unsafeRead }
        defer { _ = setiopolicy_np(policy, IOPOL_SCOPE_THREAD, previous) }
        guard getiopolicy_np(policy, IOPOL_SCOPE_THREAD) == IOPOL_MATERIALIZE_DATALESS_FILES_OFF else {
            throw CloudError.unsafeRead
        }
        var files = [CloudFile]()
        var totals = [CloudProvider: CloudTotals]()
        var accounts = [CloudAccount: CloudTotals]()
        var total = CloudTotals()
        var first = [String: URL]()
        var copies = Set<URL>()
        var skipped = 0
        var examined = 0
        for (base, provider) in try locations(folder, ignoring: ignored, skipped: &skipped) {
            try CarePacing.checkpoint()
            let start = folder ?? base
            if ignored.contains(start) { skipped += 1; continue }
            guard let device = safeFolder(start, under: base), goalDevice == nil || goalDevice == device else {
                if folder != nil { throw CloudError.unavailable }
                skipped += 1
                continue
            }
            let account = CloudAccount(root: base, provider: provider)
            let phase = "Checking \(account.name) metadata"
            progress(phase, examined)
            var stack = [start]
            while let dir = stack.popLast() {
                try CarePacing.checkpoint()
                guard safeFolder(dir, under: base) == device, let entries = try? FileManager.default.contentsOfDirectory(
                    at: dir, includingPropertiesForKeys: [], options: .skipsHiddenFiles) else {
                    if dir == folder { throw CloudError.unavailable }
                    skipped += 1
                    continue
                }
                if totals[provider] == nil { totals[provider] = CloudTotals() }
                if accounts[account] == nil { accounts[account] = CloudTotals() }
                for url in entries {
                    try CarePacing.checkpoint()
                    if ignored.contains(url) { continue }
                    examined += 1
                    if examined.isMultiple(of: 128) { progress(phase, examined) }
                    guard let info = metadata(url), info.st_dev == device else { skipped += 1; continue }
                    if info.st_mode & S_IFMT == S_IFDIR { stack.append(url); continue }
                    guard let file = inspect(url, info: info, account: account),
                          file.allocated <= Int64.max - total.local, file.size <= Int64.max - total.logical
                    else { skipped += 1; continue }
                    if goalDevice != nil {
                        guard file.allocated > 0, file.complete,
                              file.canRelease || (provider != .iCloud && !pinned(url)) else { continue }
                    }
                    files.append(file)
                    totals[provider]?.add(file)
                    accounts[account]?.add(file)
                    total.add(file)
                    if file.allocated > 0 {
                        // The default metadata scan never opens file contents.
                        let key = "\(file.size)/\(url.lastPathComponent)"
                        if let other = first[key] { copies.insert(other); copies.insert(url) }
                        else { first[key] = url }
                    }
                }
            }
        }
        try CarePacing.checkpoint()
        files.sort { $0.allocated == $1.allocated ? $0.size > $1.size : $0.allocated > $1.allocated }
        return CloudReport(folder: folder, files: files, skipped: skipped, providers: totals,
                           accounts: accounts, total: total, possibleCopies: copies)
    }

    public func compareCopies(in folder: URL?, including local: URL?, scanner: Scanner,
                              progress: @Sendable (String, Int) -> Void = { _, _ in }) throws -> CloudReport {
        try CarePacing.checkpoint()
        // An item can become a placeholder between lstat and open. Keep this scope synchronous.
        let policy = IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES
        let previous = getiopolicy_np(policy, IOPOL_SCOPE_THREAD)
        guard previous >= 0, setiopolicy_np(policy, IOPOL_SCOPE_THREAD, IOPOL_MATERIALIZE_DATALESS_FILES_OFF) == 0
        else { throw CloudError.unsafeRead }
        defer { _ = setiopolicy_np(policy, IOPOL_SCOPE_THREAD, previous) }
        guard getiopolicy_np(policy, IOPOL_SCOPE_THREAD) == IOPOL_MATERIALIZE_DATALESS_FILES_OFF else {
            throw CloudError.unsafeRead
        }
        if let local {
            guard scanner.permitsExplorerFolder(local),
                  !local.pathComponents.starts(with: root.pathComponents),
                  providers.map({ !local.pathComponents.starts(with: $0.pathComponents) }) ?? true
            else { throw ScanError.unsupportedFolder }
        }
        var report = try scan(folder, ignoring: scanner.ignored, progress: progress)
        let accounts = Set(report.accounts.keys.filter {
            (try? $0.root.resourceValues(forKeys: [.volumeIsLocalKey]).volumeIsLocal) == true
        })
        var skipped = 0
        var candidates = [FileItem]()
        var cloud = [URL: CloudFile]()
        for file in report.files where file.status != .cloudOnly {
            try CarePacing.checkpoint()
            guard accounts.contains(file.account), !file.pinned, file.complete, file.allocated > 0,
                  file.provider != .iCloud || file.canRelease,
                  let info = metadata(file.url), Stamp(info) == file.stamp,
                  let item = FileItem(file.url, info: info), Downloads.isComplete(item)
            else { skipped += 1; continue }
            candidates.append(item)
            cloud[file.url] = file
        }
        if let local, !candidates.isEmpty {
            let sizes = Set(candidates.map(\.size))
            let files = try scanner.scan(.files(local), progress: progress)
            skipped += files.skipped
            for item in files.files where sizes.contains(item.size) {
                try CarePacing.checkpoint()
                guard scanner.permitsExplorerFolder(item.url.deletingLastPathComponent()),
                      !FileManager.default.isUbiquitousItem(at: item.url)
                else { skipped += 1; continue }
                candidates.append(item)
            }
        }
        progress("Comparing local file contents", 0)
        let result = try Duplicates.find(in: candidates) { progress("Comparing local file contents", $0) }
        let groups = result.groups.compactMap { group -> CloudComparison.Match? in
            let matches = group.compactMap { cloud[$0.url] }
            guard !matches.isEmpty else { return nil }
            return .init(cloud: matches, local: group.filter { cloud[$0.url] == nil })
        }
        report.comparison = CloudComparison(groups: groups, localFolder: local, skipped: skipped + result.skipped)
        return report
    }

    /// Only the original inode becoming dataless confirms a local state change.
    public func verifyProvider(_ file: CloudFile, ignoring rules: IgnoreList) -> Bool {
        guard file.provider != .iCloud, file.suggested, !rules.contains(file.url),
              let providers, file.account.root.deletingLastPathComponent().standardizedFileURL == providers.standardizedFileURL,
              let device = safeFolder(file.url.deletingLastPathComponent(), under: file.account.root),
              let current = metadata(file.url), current.st_dev == device, current.st_dev == file.stamp.device,
              current.st_ino == file.stamp.inode, current.st_birthtimespec.tv_sec == file.stamp.birth,
              current.st_birthtimespec.tv_nsec == file.stamp.birthNanos, current.st_size == file.size,
              let latest = inspect(file.url, info: current, account: file.account) else { return false }
        return latest.status == .cloudOnly
    }

    public func release(_ files: [CloudFile]) -> [CloudReceipt] {
        files.map { file in
            do {
                try Task.checkCancellation()
                let dir = file.url.deletingLastPathComponent()
                guard file.canRelease, file.account.root == root, let device = safeFolder(dir, under: root),
                      let info = metadata(file.url), info.st_dev == device, Stamp(info) == file.stamp,
                      inspect(file.url, info: info, account: file.account) == file, safeFolder(dir, under: root) == device,
                      let last = metadata(file.url), Stamp(last) == file.stamp else {
                    return CloudReceipt(file: file, failure: "The file, folder or sync status changed. Scan iCloud Drive again.")
                }
                try Task.checkCancellation()
                try evict(file.url)
                return CloudReceipt(file: file, failure: nil)
            } catch {
                return CloudReceipt(file: file, failure: error.localizedDescription)
            }
        }
    }
}


/// Store review hints only. Restoring always rereads inventory without opening contents.
public struct CloudDraft: Codable, Sendable {
    public let date: Date
    public let folder: URL?
    public let filter: CloudReport.Filter
    public let provider: CloudProvider?
    public let account: URL?
    private let marks: [URL: Stamp]
    public var count: Int { marks.count }

    public init(report: CloudReport, selected: Set<URL>, filter: CloudReport.Filter,
                provider: CloudProvider?, account: URL?) throws {
        guard report.goalStart == nil, selected.count <= BulkCleanup.capacity else { throw SupportFile.Failure.tooLarge }
        date = .now
        folder = report.folder
        self.filter = filter
        self.provider = provider
        self.account = account
        var identities = [URL: Stamp]()
        for file in report.files where file.canRelease && selected.contains(file.url) { identities[file.url] = file.stamp }
        guard identities.count == selected.count else { throw SupportFile.Failure.stale }
        marks = identities
    }

    public func restore(_ report: CloudReport) -> Set<URL> {
        guard folder == report.folder, report.goalStart == nil, (0..<604800).contains(Date.now.timeIntervalSince(date)) else { return [] }
        return Set(report.files.compactMap { $0.canRelease && marks[$0.url] == $0.stamp ? $0.url : nil })
    }

    private static func file(_ home: URL) -> SupportFile { SupportFile(home: home, filename: "CloudReview.json") }

    public func save(home: URL) throws {
        let file = Self.file(home)
        _ = try file.write(JSONEncoder().encode(self), replacing: file.read().stamp)
    }

    public static func forget(home: URL) throws {
        let file = file(home)
        if let stamp = try file.read().stamp { try file.forget(stamp) }
    }

    public static func load(home: URL, now: Date = .now) throws -> Self? {
        let file = file(home)
        let (stamp, data) = try file.read()
        guard let stamp else { return nil }
        guard let data else { throw SupportFile.Failure.storage }
        let draft = try JSONDecoder().decode(Self.self, from: data)
        guard draft.count <= BulkCleanup.capacity, (0..<604800).contains(now.timeIntervalSince(draft.date)) else {
            try file.forget(stamp)
            return nil
        }
        return draft
    }
}
