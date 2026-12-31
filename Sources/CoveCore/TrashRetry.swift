import Foundation

/// Identity hints for one failed regular-file move. Never reuse a comparison or selection.
struct TrashRetry: Codable, Sendable {
    enum Category: String, Codable, Sendable {
        case caches = "App caches", logs = "Old logs", installers = "Installers"
        case downloads = "Downloads", files = "Large & Old", copies = "Duplicates"
        case explorer = "Space Explorer"

        var kind: Kind? {
            switch self {
            case .caches: .caches
            case .logs: .logs
            case .installers: .installers
            default: nil
            }
        }

        func scope(root: URL) -> Scope {
            switch self {
            case .downloads: .downloads
            case .files: .files(root)
            case .copies: .duplicates(root)
            case .explorer: .space(root)
            default: .cleanup
            }
        }
    }

    struct Reference: Codable, Sendable {
        let url: URL
        let stamp: Stamp
        let parent: Stamp
        let root: URL
        let directory: Stamp

        init?(explorer file: FileItem, root: URL, directory: Stamp) {
            guard let info = directoryInfo(file.url.deletingLastPathComponent()) else { return nil }
            self.root = URL(filePath: root.path, directoryHint: .isDirectory)
            self.directory = directory
            parent = Stamp(info)
            url = file.url
            stamp = file.stamp
        }

        init?(_ file: FileItem, category: Category, plan: TrashPlan) {
            if category == .explorer {
                guard let original = plan.retryChecks[file.url], original.stamp == file.stamp else { return nil }
                self = original
                return
            }
            let folder = file.url.deletingLastPathComponent()
            guard let info = directoryInfo(folder) else { return nil }
            url = file.url
            stamp = file.stamp
            parent = Stamp(info)
            if let kind = category.kind {
                root = plan.scanner.home.appending(path: kind.path, directoryHint: .isDirectory)
                guard let info = directoryInfo(root) else { return nil }
                directory = Stamp(info)
            } else {
                guard let base = plan.folders.first(where: { folder.pathComponents.starts(with: $0.url.pathComponents) })
                else { return nil }
                root = base.url
                directory = base.stamp
            }
        }

        func matchesFolders() -> Bool {
            guard let base = directoryInfo(root), TrashRecovery.sameObject(directory, base),
                  let folder = directoryInfo(url.deletingLastPathComponent()),
                  TrashRecovery.sameObject(parent, folder) else { return false }
            return true
        }

        func refresh(_ category: Category, scanner: Scanner, smart: Bool, folders: [URL],
                     requireSameFile: Bool, now: Date) -> FileItem? {
            guard url.isFileURL, !url.path.contains("\0"), url.standardizedFileURL == url,
                  URL(filePath: url.path, directoryHint: .notDirectory) == url,
                  root.isFileURL, root.standardizedFileURL == root,
                  URL(filePath: root.path, directoryHint: .isDirectory) == root,
                  root.pathComponents.starts(with: scanner.home.pathComponents),
                  url.pathComponents.starts(with: root.pathComponents),
                  !url.pathComponents.dropFirst(root.pathComponents.count).contains(where: { $0.hasPrefix(".") }),
                  !scanner.ignored.overlaps(url) else { return nil }
            if category == .explorer {
                guard !smart, requireSameFile, scanner.permitsExplorerFolder(root), matchesFolders(),
                      let file = FileItem.capture(url), file.stamp == stamp, scanner.permitsExplorer(file) else { return nil }
                return file
            }
            if let kind = category.kind {
                guard root == scanner.home.appending(path: kind.path, directoryHint: .isDirectory) else { return nil }
            } else if category == .downloads && root != scanner.downloadsRoot { return nil }
            if smart && (category.kind == nil || category == .installers) {
                guard folders.contains(where: { $0.path == root.path }) else { return nil }
            }
            guard scanner.permitsMove(from: url.deletingLastPathComponent(), scope: category.scope(root: root)),
                  matchesFolders(), let file = FileItem.capture(url), file.stamp.device == directory.device,
                  !requireSameFile || file.stamp == stamp,
                  category.kind?.accepts(file, at: now) != false,
                  category == .logs || category == .caches || Downloads.isComplete(file) else { return nil }
            if smart && (category == .files || category == .copies) {
                guard Downloads.category(of: file) != .installers,
                      category == .copies || FileQuery.Filter.candidates.includes(file, on: now) else { return nil }
            }
            return file
        }
    }

    let file: Reference
    let keeper: Reference?
    let allocated: Int64?

    init?(_ item: FileItem, category: Category, plan: TrashPlan) {
        guard let file = Reference(item, category: category, plan: plan) else { return nil }
        self.file = file
        allocated = item.allocated
        if category == .copies {
            guard let kept = plan.keepers[item.url], let reference = Reference(kept, category: category, plan: plan)
            else { return nil }
            keeper = reference
        } else { keeper = nil }
    }

    /// A changed transfer can appear only in a fresh, unselected inventory. Duplicates always
    /// require the exact original keeper, its identity and a new byte and metadata comparison.
    static func inventory(_ hints: [TrashRetry], category: Category, home: URL, ignored: IgnoreList,
                          smart: Bool, folders: [URL], requireSameFile: Bool, now: Date) throws -> Report? {
        guard let first = hints.first, Set(hints.map(\.file.url)).count == hints.count,
              hints.allSatisfy({ ($0.keeper != nil) == (category == .copies) }) else { return nil }
        var scanner = Scanner(home: home)
        scanner.ignored = ignored
        var report = Report(scope: category.scope(root: first.file.root), home: home)
        report.targetedRescan = true
        report.examined = hints.count
        var copies = [URL: [FileItem]]()
        var roots = Set<URL>()
        func refresh(_ ref: Reference) -> FileItem? {
            ref.refresh(category, scanner: scanner, smart: smart, folders: folders,
                        requireSameFile: requireSameFile || category == .copies, now: now)
        }
        for hint in hints {
            try Task.checkCancellation()
            guard let file = refresh(hint.file) else {
                if ignored.overlaps(hint.file.url) { report.ignored += 1 }
                else { report.skip("Still transferring, unavailable or no longer eligible · \(hint.file.url.path)") }
                continue
            }
            if category == .copies {
                guard let ref = hint.keeper, let kept = refresh(ref), kept.url != file.url,
                      (try? Duplicates.identical(file, kept)) == true else { continue }
                copies[kept.url, default: [kept]].append(file)
                if roots.insert(ref.root).inserted { report.folders.append((ref.root, ref.directory)) }
            } else if let kind = category.kind {
                report.groups.append(Group(kind: kind, title: file.url.lastPathComponent, files: [file]))
            } else { report.files.append(file) }
            if roots.insert(hint.file.root).inserted { report.folders.append((hint.file.root, hint.file.directory)) }
        }
        try Task.checkCancellation()
        guard let root = report.roots.first else { return nil }
        report.scope = category.scope(root: root)
        if category == .copies {
            guard copies.keys.allSatisfy({ key in !hints.contains { $0.file.url == key } }) else { return nil }
            report.groups = copies.values.map { Group(kind: .copies, title: $0[0].url.lastPathComponent, files: $0) }
        }
        return report
    }
}

extension TrashPlan {
    func retryCategory(for file: FileItem) -> TrashRetry.Category? {
        if comparesImages { return nil }
        if keepers[file.url] != nil { return .copies }
        switch scope {
        case .downloads: return .downloads
        case .files: return .files
        case .space: return .explorer
        case .cleanup:
            return [TrashRetry.Category.caches, .logs, .installers].first { category in
                guard let kind = category.kind else { return false }
                return file.url.pathComponents.starts(with: scanner.home.appending(path: kind.path).pathComponents)
            }
        default: return nil
        }
    }
}
