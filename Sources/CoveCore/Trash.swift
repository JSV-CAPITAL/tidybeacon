import Foundation

public struct Receipt: Sendable {
    public let file: FileItem
    public let failure: String?
    public internal(set) var recovery: TrashRecovery?
}

public struct TrashPlan: Identifiable, Sendable {
    public let id = UUID()
    private let scope: Scope
    private let comparisonScope: Scope
    private let scanner: Scanner
    public let files: [FileItem]
    public let keepers: [URL: FileItem]
    public var comparesImages: Bool {
        if case .similar = scope { return true }
        return false
    }
    public var bytes: Int64 { files.reduce(0) { $0 + $1.allocated } }

    public init?(report: Report, selection: Set<URL>) {
        guard !selection.isEmpty else { return nil }
        var files: [FileItem] = []
        switch report.scope {
        case .files, .downloads: files = report.files.filter { selection.contains($0.url) }
        default: break
        }
        var keepers: [URL: FileItem] = [:]
        for group in report.groups {
            let picked = group.files.filter { selection.contains($0.url) }
            if picked.isEmpty { continue }
            if group.kind == .copies || group.kind == .similar {
                guard let keeper = group.files.first(where: { !selection.contains($0.url) }) else { return nil }
                for item in picked { keepers[item.url] = keeper }
            }
            files += picked
        }
        guard files.count == selection.count else { return nil }
        scope = report.scope
        comparisonScope = report.scope
        scanner = Scanner(home: report.home)
        self.files = files
        self.keepers = keepers
    }

    public init?(smart: SmartReport, selection: Set<URL>) {
        guard !selection.isEmpty else { return nil }
        var pending = selection
        var files = [FileItem]()
        var keepers = [URL: FileItem]()
        for section in smart.suggestions {
            for file in section.files where pending.remove(file.url) != nil {
                if section.id == .copies {
                    guard let kept = section.keepers[file.url], !selection.contains(kept.url) else { return nil }
                    keepers[file.url] = kept
                }
                files.append(file)
            }
        }
        guard pending.isEmpty else { return nil }
        scanner = Scanner(home: smart.cleanup.home)
        scope = .cleanup
        comparisonScope = .duplicates(scanner.downloadsRoot)
        self.files = files
        self.keepers = keepers
    }

    public func moveToTrash(ignoring ignored: IgnoreList = .init(), progress: @Sendable (Int) -> Void) -> [Receipt] {
        process(ignoring: ignored, progress: progress, move: TrashRecovery.trash)
    }

    func execute(ignoring ignored: IgnoreList = .init(), progress: (Int) -> Void = { _ in }, move: (URL) throws -> Void) -> [Receipt] {
        process(ignoring: ignored, progress: progress) { try move($0); return nil }
    }

    func process(ignoring ignored: IgnoreList, shouldStop: () -> Bool = { false }, progress: (Int) -> Void,
                         move: (URL) throws -> TrashRecovery?) -> [Receipt] {
        var receipts = [Receipt]()
        for file in files {
            if shouldStop() { break }
            var recovery: TrashRecovery?
            let error: String? = autoreleasepool {
                do {
                    guard !ignored.contains(file.url), keepers[file.url].map({ !ignored.contains($0.url) }) ?? true else {
                        return "An item is now on the Ignore List. Scan again."
                    }
                    if let keeper = keepers[file.url] {
                        if keeper.url.pathComponents.starts(with: scanner.downloadsRoot.pathComponents),
                           !Downloads.isComplete(keeper) { return "The retained download may be incomplete. Scan again." }
                        let matches = comparesImages
                            ? SimilarImages.matches(file, keeper)
                            : try Duplicates.identical(file, keeper)
                        guard matches else { return "The retained file changed or no longer matches." }
                    }
                    let source = keepers[file.url] == nil ? scope : comparisonScope
                    guard scanner.permitsMove(from: file.url.deletingLastPathComponent(), scope: source) else {
                        return "The folder is now excluded or inaccessible. Scan again."
                    }
                    if file.url.pathComponents.starts(with: scanner.downloadsRoot.pathComponents),
                       !Downloads.isComplete(file) { return "This download may be incomplete. Try again after it finishes." }
                    guard file.isCurrent() else { return "File changed or is no longer accessible. Scan again." }
                    recovery = try move(file.url)
                    return nil
                } catch {
                    return error.localizedDescription
                }
            }
            receipts.append(Receipt(file: file, failure: error, recovery: recovery))
            if receipts.count.isMultiple(of: 10) || receipts.count == files.count { progress(receipts.count) }
        }
        return receipts
    }
}
