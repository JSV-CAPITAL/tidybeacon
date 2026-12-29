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
        let cleanup: Report
        if !tools.contains(.cleanup) {
            cleanup = previous?.cleanup ?? Report(scope: .cleanup, home: home)
        } else {
            let installers = roots.contains {
                $0.isFileURL && ($0.host() ?? "").isEmpty && $0.query() == nil && $0.fragment() == nil && $0.path == downloadsRoot.path
            }
            cleanup = try scan(.cleanup, includeInstallers: installers, previewCleanup: previewCleanup, progress: progress)
            try completed(.cleanup(cleanup, installers: installers))
            try CarePacing.checkpoint()
        }
        let inventory: (files: Report?, downloads: Report?, coverage: [SmartReport.Folder])
        var duplicates: Report?, similar: Report?
        var count = 0
        var bytes: Int64 = 0
        if !readingFolders, let previous {
            inventory = (previous.files, previous.downloads, previous.coverage)
            duplicates = previous.duplicates
            similar = previous.similar
            (count, bytes) = previous.largeOrOld
        } else if !readingFolders {
            inventory = (nil, nil, [])
        } else {
            // A failed retry must clear the previous comparison and its suggested extra copies.
            inventory = try fileInventory(roots, progress: progress)
            if let files = inventory.files, let root = files.roots.first {
                if tools.contains(.files) {
                    for file in files.files {
                        try CarePacing.checkpoint()
                        if FileQuery.Filter.candidates.includes(file, on: files.date) {
                            count += 1
                            bytes += file.allocated
                        }
                    }
                    try completed(.files(files, count: count, bytes: bytes))
                    try CarePacing.checkpoint()
                }
                if tools.contains(.duplicates) {
                    var copies = try comparison(files, scope: .duplicates(root), retrying: previous?.duplicates, progress: progress)
                    copies.duplicateCoverage?.requestedRoots = roots
                    copies.copySelection = copySelection
                    duplicates = copies
                    try completed(.duplicates(copies))
                    try CarePacing.checkpoint()
                }
                if tools.contains(.similar), includeSimilar { similar = try comparison(files, scope: .similar(root), progress: progress) }
            }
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
            SmartReport.Suggestion(.copies, groups: duplicates?.groups ?? [], copySelection: copySelection)
        ].filter { !$0.files.isEmpty }
        try CarePacing.checkpoint()
        return SmartReport(suggestions: suggestions, cleanup: cleanup, coverage: inventory.coverage,
                           files: readingFolders && !tools.contains(.files) ? nil : inventory.files, downloads: inventory.downloads, duplicates: duplicates, similar: similar,
                           xcode: xcode.items, xcodeSkipped: xcode.skipped, date: previous?.date ?? .now,
                           largeOrOld: (count, bytes))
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

    private func fileInventory(_ roots: [URL], progress: @Sendable (String, Int) -> Void) throws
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
                part.files = try walk(root, kind: nil, report: &part) { _, count in progress(phase, offset + count) }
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
            combined.examined += part.examined
            combined.ignored += part.ignored
            combined.excluded += part.excluded
            combined.skipped += part.skipped
            combined.accessDenied += part.accessDenied
            combined.issues += part.issues.prefix(12 - combined.issues.count)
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
