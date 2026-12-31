import Darwin
import Foundation

public struct SmartReport: Sendable {
    public struct Folder: Identifiable, Sendable {
        public let id: URL
        public let status: String
        public let files: Int
        public let examined: Int
        public let ignored: Int
        public let excluded: Int
        public let skipped: Int
        public let accessDenied: Int

        init(_ url: URL, _ status: String, _ report: Report) {
            id = url
            self.status = status
            files = report.files.count
            examined = report.examined
            ignored = report.ignored
            excluded = report.excluded
            skipped = report.skipped
            accessDenied = report.accessDenied
        }
    }

    public struct Suggestion: Identifiable, Sendable {
        public let id: Kind
        public let files: [FileItem]
        public let bytes: Int64
        public let keepers: [URL: FileItem]

        fileprivate init(_ kind: Kind, groups: [Group], copySelection: CopySelection = .oldest) throws {
            var files = [FileItem]()
            var keepers = [URL: FileItem]()
            for group in groups where group.kind == kind {
                try CarePacing.checkpoint()
                if kind == .copies {
                    // Keep installers in their own review, even if an identical file has a different extension.
                    guard !group.files.contains(where: { Downloads.category(of: $0) == .installers }),
                          let kept = copySelection.keeper(in: group) else { continue }
                    for file in group.files where file.url != kept.url {
                        files.append(file)
                        keepers[file.url] = kept
                    }
                } else {
                    files += group.files
                }
            }
            id = kind
            self.files = files.sorted { $0.allocated > $1.allocated }
            self.keepers = keepers
            bytes = files.reduce(0) { $0 + $1.allocated }
        }
    }

    public let suggestions: [Suggestion]
    public let cleanup: Report
    public let coverage: [Folder]
    public let files: Report?
    public let downloads: Report?
    public var allDownloads: Report? {
        var review = downloads
        review?.scope = .downloads
        return review
    }
    public let duplicates: Report?
    public let similar: Report?
    public let xcode: [ToolItem]
    public let xcodeSkipped: Int
    public let date: Date
    public let largeOrOld: (count: Int, bytes: Int64)
    // Positions always refer to the immutable file inventory from this same scan.
    var candidateOffsets: [Int]?
    var phaseTimes: [String: Duration] = [:]
}

extension Scanner {
    public func smartScan(fileFolders: [URL]? = nil, includeSimilar: Bool = false, copySelection: CopySelection = .oldest,
                          progress: @Sendable (String, Int) -> Void = { _, _ in }) throws -> SmartReport {
        try smartScan(fileFolders: fileFolders, includeSimilar: includeSimilar, copySelection: copySelection, previous: nil,
                      tools: Set(CareTool.allCases), progress: progress)
    }

    func smartScan(fileFolders: [URL]?, includeSimilar: Bool, copySelection: CopySelection, previous: SmartReport?, tools: Set<CareTool>,
                   previewCleanup: Bool = false, completed: (CareCheck) throws -> Void = { _ in },
                   progress: @Sendable (String, Int) -> Void) throws -> SmartReport {
        try CarePacing.checkpoint()
        let readingFolders = !tools.isDisjoint(with: CareTool.folderChecks)
        if let previous, !readingFolders, tools.isDisjoint(with: [.cleanup, .developer]) { return previous }
        let roots = fileFolders ?? [downloadsRoot]
        var cleanup: Report
        var pendingInstallers = false
        if !tools.contains(.cleanup) {
            cleanup = previous?.cleanup ?? Report(scope: .cleanup, home: home)
        } else {
            let installers = roots.contains {
                $0.isFileURL && ($0.host() ?? "").isEmpty && $0.query() == nil && $0.fragment() == nil && $0.path == downloadsRoot.path
            }
            pendingInstallers = installers && readingFolders
            cleanup = try scan(.cleanup, includeInstallers: installers && !readingFolders, previewCleanup: previewCleanup, progress: progress)
            if !pendingInstallers { try completed(.cleanup(cleanup, installers: installers)) }
            try CarePacing.checkpoint()
        }
        let inventory: (files: Report?, downloads: Report?, coverage: [SmartReport.Folder])
        var duplicates: Report?, similar: Report?
        var count = 0
        var offsets = [Int]()
        var times = [String: Duration]()
        var bytes: Int64 = 0
        if !readingFolders, let previous {
            inventory = (previous.files, previous.downloads, previous.coverage)
            duplicates = previous.duplicates
            similar = previous.similar
            (count, bytes) = previous.largeOrOld
            offsets = previous.candidateOffsets ?? []
        } else if !readingFolders {
            inventory = (nil, nil, [])
        } else {
            // A failed retry must clear the previous comparison and its suggested extra copies.
            // Publish the shallow installer review before descending into Downloads. Never
            // walk the same root twice or treat a nested installer as a cleanup candidate.
            let discovery = ContinuousClock.now
            inventory = try fileInventory(roots, downloadsRead: { report, files in
                guard pendingInstallers else { return }
                pendingInstallers = false
                try cleanup.includeInstallers(from: report, files: files)
                try completed(.cleanup(cleanup, installers: true))
                try CarePacing.checkpoint()
                // The preview may have waited for a browser review or a paused
                // user. Do not follow queued child paths into a replacement.
                guard let folder = report.folders.first, let info = directoryInfo(folder.url),
                      TrashRecovery.sameObject(folder.stamp, info), allowed(folder.url)
                else { throw ScanError.changedFolder }
            }, progress: progress)
            times["inventory"] = ContinuousClock.now - discovery
            if pendingInstallers {
                if ignored.contains(downloadsRoot) {
                    cleanup.ignored += 1
                } else {
                    cleanup.skip("Couldn’t open \(downloadsRoot.path).")
                    cleanup.accessDenied += inventory.coverage.first { $0.id.path == downloadsRoot.path }?.accessDenied ?? 0
                }
                try completed(.cleanup(cleanup, installers: true))
                try CarePacing.checkpoint()
            }
            if let files = inventory.files, let root = files.roots.first {
                if tools.contains(.files) {
                    let filtering = ContinuousClock.now
                    for (offset, file) in files.files.enumerated() {
                        try CarePacing.checkpoint()
                        if FileQuery.Filter.candidates.includes(file, on: files.date) {
                            offsets.append(offset)
                            count += 1
                            bytes += file.allocated
                        }
                    }
                    times["filter"] = ContinuousClock.now - filtering
                    try completed(.files(files, count: count, bytes: bytes))
                    try CarePacing.checkpoint()
                }
                if tools.contains(.duplicates) {
                    let comparisonStart = ContinuousClock.now
                    var copies = try comparison(files, scope: .duplicates(root), retrying: previous?.duplicates, progress: progress)
                    times["duplicates"] = ContinuousClock.now - comparisonStart
                    copies.duplicateCoverage?.requestedRoots = roots
                    copies.copySelection = copySelection
                    duplicates = copies
                    try completed(.duplicates(copies))
                    try CarePacing.checkpoint()
                }
            }
        }
        let copies = try SmartReport.Suggestion(.copies, groups: duplicates?.groups ?? [], copySelection: copySelection)
        if previewCleanup {
            // Installers can also occur in comparisons. Keep grouped and unreadable installers
            // out of the draft until users can review the full comparison.
            let installers = cleanup.groups.filter { $0.kind == .installers }.flatMap(\.files)
            if !installers.isEmpty {
                var eligible = Set(installers.map(\.url))
                for file in duplicates?.duplicateCoverage?.unreadable ?? [] { eligible.remove(file.url) }
                for group in duplicates?.groups ?? [] where !eligible.isEmpty {
                    try CarePacing.checkpoint()
                    eligible.subtract(group.files.lazy.map(\.url))
                }
                preview(.installers, SmartCleanup.Entry.files(installers.filter { eligible.contains($0.url) }))
            }
            if let duplicates, !copies.files.isEmpty {
                preview(SmartCleanup.copyCategory(inventory.coverage, downloads: inventory.downloads),
                        SmartCleanup.Entry.files(copies.files, keeping: copies.keepers), copyRoots: duplicates.folders)
            }
            try CarePacing.checkpoint()
        }
        if tools.contains(.similar), includeSimilar, let files = inventory.files, let root = files.roots.first {
            let imageStart = ContinuousClock.now
            similar = try comparison(files, scope: .similar(root), progress: progress)
            times["images"] = ContinuousClock.now - imageStart
        }
        let xcode: (items: [ToolItem], skipped: Int)
        if !tools.contains(.developer) {
            xcode = (previous?.xcode ?? [], previous?.xcodeSkipped ?? 0)
        } else {
            progress("Checking Xcode build folders", 0)
            do { xcode = try XcodeStorage(home: home).scan(ignoring: ignored) }
            catch is CancellationError { throw CancellationError() }
            catch { xcode = ([], 1) }
        }
        try CarePacing.checkpoint()
        let suggestions = try [
            SmartReport.Suggestion(.caches, groups: cleanup.groups),
            SmartReport.Suggestion(.logs, groups: cleanup.groups),
            copies
        ].filter { !$0.files.isEmpty }
        try CarePacing.checkpoint()
        return SmartReport(suggestions: suggestions, cleanup: cleanup, coverage: inventory.coverage,
                           files: readingFolders && !tools.contains(.files) ? nil : inventory.files, downloads: inventory.downloads, duplicates: duplicates, similar: similar,
                           xcode: xcode.items, xcodeSkipped: xcode.skipped, date: previous?.date ?? .now,
                           largeOrOld: (count, bytes), candidateOffsets: offsets.count == count ? offsets : nil, phaseTimes: times)
    }

    public func rescan(_ report: Report, progress: @Sendable (String, Int) -> Void = { _, _ in }) throws -> Report {
        guard report.roots.count > 1 else { return try scan(report.scope, progress: progress) }
        guard let files = try fileInventory(report.roots, progress: progress).files,
              let root = files.roots.first else { throw ScanError.unsupportedFolder }
        switch report.scope {
        case .files: return files
        case .duplicates: return try comparison(files, scope: .duplicates(root), progress: progress)
        case .similar: return try comparison(files, scope: .similar(root), progress: progress)
        default: throw ScanError.unsupportedFolder
        }
    }

    public func retryComparisons(_ prior: Report, progress: @Sendable (String, Int) -> Void = { _, _ in }) throws -> Report {
        guard prior.home == home, case .duplicates = prior.scope, !prior.targetedRescan,
              let coverage = prior.duplicateCoverage, !coverage.requestedRoots.isEmpty,
              let files = try fileInventory(coverage.requestedRoots, progress: progress).files,
              let root = files.roots.first else { throw ScanError.unsupportedFolder }
        var next = try comparison(files, scope: .duplicates(root), retrying: prior, progress: progress)
        next.duplicateCoverage?.requestedRoots = coverage.requestedRoots
        next.copySelection = prior.copySelection
        return next
    }

    private func comparison(_ files: Report, scope: Scope, retrying prior: Report? = nil,
                            progress: @Sendable (String, Int) -> Void) throws -> Report {
        var report = files
        report.scope = scope
        report.files = []
        try compare(files.files, report: &report, retrying: prior, progress: progress)
        return report
    }

    private func fileInventory(_ roots: [URL], downloadsRead: (Report, [FileItem]) throws -> Void = { _, _ in },
                               progress: @Sendable (String, Int) -> Void) throws
        -> (files: Report?, downloads: Report?, coverage: [SmartReport.Folder]) {
        var combined = Report(scope: .files(home), home: home)
        var downloads: Report?
        var coverage = [SmartReport.Folder]()
        var seen = Set<URL>()
        var scanned = Set<ino_t>()
        let phase = roots.count == 1 && roots.first?.path == downloadsRoot.path ? "Reading Downloads" : "Reading selected folders"
        // Visit parents before children. Check folder identity too, for alternate casing on APFS.
        for requested in roots.sorted(by: { $0.pathComponents.count < $1.pathComponents.count }) {
            try CarePacing.checkpoint()
            let root = requested.hasDirectoryPath ? requested : requested.appendingPathComponent("", isDirectory: true)
            guard seen.insert(root).inserted else { continue }
            var part = Report(scope: .files(root), home: home)
            let status: String
            if ignored.contains(root) {
                part.ignored = 1
                part.skip("Ignored folder: \(root.path)")
                status = "Ignored"
            } else if !allowed(root, accessDenied: &part.accessDenied) {
                part.skip("Protected or unavailable folder: \(root.path)")
                status = "Unavailable"
            } else if covered(root, by: scanned) {
                status = "Included above"
            } else {
                let offset = combined.examined
                part.files = try walk(root, kind: nil, report: &part, rootRead: { summary, files in
                    if root.path == downloadsRoot.path {
                        try downloadsRead(summary, files)
                        progress(phase, offset + summary.examined)
                    }
                }) { _, count in
                    progress(phase, offset + count)
                }
                if let stamp = part.folders.first?.stamp { scanned.insert(stamp.inode) }
                if root.pathComponents == downloadsRoot.pathComponents, !part.folders.isEmpty {
                    part.files.sort { $0.allocated > $1.allocated }
                    downloads = part
                }
                status = part.skipped > 0 ? "Partial" : "Scanned"
            }
            coverage.append(.init(root, status, part))
            combined.folders += part.folders
            combined.files += part.files
            combined.includeCoverage(part)
        }
        guard let first = combined.roots.first else { return (nil, nil, coverage) }
        combined.scope = .files(first)
        if combined.roots.count > 1 || downloads == nil { combined.files.sort { $0.allocated > $1.allocated } }
        return (combined, downloads, coverage)
    }

    private func covered(_ folder: URL, by scanned: Set<ino_t>) -> Bool {
        guard !scanned.isEmpty else { return false }
        var parent = folder
        while parent.pathComponents.count > home.pathComponents.count {
            if let info = directoryInfo(parent), scanned.contains(info.st_ino) { return true }
            parent.deleteLastPathComponent()
        }
        return false
    }
}

private extension Report {
    mutating func includeInstallers(from root: Report, files: [FileItem]) throws {
        var installers = [Group]()
        for file in files {
            try CarePacing.checkpoint()
            if Kind.installers.accepts(file, at: date) {
                installers.append(Group(kind: .installers, title: file.url.lastPathComponent, files: [file]))
            }
        }
        groups += installers.sorted { $0.bytes > $1.bytes }
        // Every top-level folder counts as excluded for this shallow review,
        // including directories that the personal file walk will descend into.
        let excluded = root.examined - root.skipped - installers.count
        guard excluded >= 0 else { throw ScanError.changedFolder }
        includeCoverage(root, excluded: excluded)
    }

    mutating func includeCoverage(_ part: Report, excluded: Int? = nil) {
        examined += part.examined
        ignored += part.ignored
        self.excluded += excluded ?? part.excluded
        skipped += part.skipped
        accessDenied += part.accessDenied
        issues += part.issues.prefix(max(0, 12 - issues.count))
    }
}
