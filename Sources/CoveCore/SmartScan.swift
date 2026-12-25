import Foundation

public struct SmartReport: Sendable {
    public struct Suggestion: Identifiable, Sendable {
        public let id: Kind
        public let files: [FileItem]
        public let bytes: Int64
        public let keepers: [URL: FileItem]

        fileprivate init(_ kind: Kind, groups: [Group]) throws {
            var files = [FileItem]()
            var keepers = [URL: FileItem]()
            for group in groups where group.kind == kind {
                try Task.checkCancellation()
                if kind == .copies {
                    // Keep installers in their own review, even if an identical file has a different extension.
                    guard !group.files.contains(where: { Downloads.category(of: $0) == .installers }),
                          let kept = CopySelection.oldest.keeper(in: group) else { continue }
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
    public let downloads: Report?
    public var allDownloads: Report? {
        var review = downloads
        review?.scope = .downloads
        return review
    }
    public let duplicates: Report?
    public let xcode: [ToolItem]
    public let xcodeSkipped: Int
    public let date: Date
    public let largeOrOld: (count: Int, bytes: Int64)
}

extension Scanner {
    public func smartScan(progress: @Sendable (String, Int) -> Void = { _, _ in }) throws -> SmartReport {
        let cleanup = try scan(.cleanup, progress: progress)
        let folder = downloadsRoot
        var downloads: Report?
        var duplicates: Report?
        var count = 0
        var bytes: Int64 = 0
        try Task.checkCancellation()
        if !ignored.contains(folder), allowed(folder) {
            let files = try scan(.files(folder)) { _, n in progress("Reading Downloads", n) }
            downloads = files
            for file in files.files where FileQuery.Filter.candidates.includes(file, on: files.date) {
                count += 1
                bytes += file.allocated
            }
            // Compare the same inventory that the user can open in Large & Old.
            var copies = Report(scope: .duplicates(folder), home: home)
            copies.examined = files.examined
            copies.ignored = files.ignored
            copies.skipped = files.skipped
            copies.issues = files.issues
            try compare(files.files, report: &copies, progress: progress)
            duplicates = copies
        }
        progress("Checking Xcode build folders", 0)
        let xcode: (items: [ToolItem], skipped: Int)
        do { xcode = try XcodeStorage(home: home).scan(ignoring: ignored) }
        catch is CancellationError { throw CancellationError() }
        catch { xcode = ([], 1) }
        try Task.checkCancellation()
        let suggestions = try [
            SmartReport.Suggestion(.caches, groups: cleanup.groups),
            SmartReport.Suggestion(.logs, groups: cleanup.groups),
            SmartReport.Suggestion(.copies, groups: duplicates?.groups ?? [])
        ].filter { !$0.files.isEmpty }
        try Task.checkCancellation()
        return SmartReport(suggestions: suggestions, cleanup: cleanup, downloads: downloads, duplicates: duplicates,
                           xcode: xcode.items, xcodeSkipped: xcode.skipped, date: .now,
                           largeOrOld: (count, bytes))
    }
}
