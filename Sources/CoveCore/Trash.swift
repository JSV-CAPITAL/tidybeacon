import Foundation

public struct Receipt: Sendable {
    public let file: FileItem
    public let failure: String?
}

public struct TrashPlan: Identifiable, Sendable {
    public let id = UUID()
    private let scope: Scope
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
        if case .files = report.scope { files = report.files.filter { selection.contains($0.url) } }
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
        scanner = Scanner(home: report.home)
        self.files = files
        self.keepers = keepers
    }

    public func moveToTrash(progress: @Sendable (Int) -> Void) -> [Receipt] {
        execute(progress: progress) { url in
            try FileManager.default.trashItem(at: url, resultingItemURL: nil)
        }
    }

    func execute(progress: (Int) -> Void = { _ in }, move: (URL) throws -> Void) -> [Receipt] {
        var receipts = [Receipt]()
        for file in files {
            let error: String? = autoreleasepool {
                do {
                    if let keeper = keepers[file.url] {
                        let matches = comparesImages
                            ? SimilarImages.matches(file, keeper)
                            : try Duplicates.identical(file, keeper)
                        guard matches else { return "The retained file changed or no longer matches." }
                    }
                    guard scanner.permitsMove(from: file.url.deletingLastPathComponent(), scope: scope) else {
                        return "The folder is now excluded or inaccessible. Scan again."
                    }
                    guard file.isCurrent() else { return "File changed or is no longer accessible. Scan again." }
                    try move(file.url)
                    return nil
                } catch {
                    return error.localizedDescription
                }
            }
            receipts.append(Receipt(file: file, failure: error))
            if receipts.count.isMultiple(of: 10) || receipts.count == files.count { progress(receipts.count) }
        }
        return receipts
    }
}
