import Foundation

public struct Receipt: Sendable {
    public let file: FileItem
    public let failure: String?
    public internal(set) var recovery: TrashRecovery?
    public internal(set) var fileUseFailure: FileUseFailure? = nil
}

public struct TrashPlan: Identifiable, Sendable {
    public let id = UUID()
    let scope: Scope
    let folders: [(url: URL, stamp: Stamp)]
    let scanner: Scanner
    private var indexedCopies = false
    var retryChecks = [URL: TrashRetry.Reference]()
    public let files: [FileItem]
    public let keepers: [URL: FileItem]
    public var supportsResume: Bool {
        guard files.count > 1 else { return false }
        switch scope {
        case .similar: return false
        case .space: return retryChecks.count == files.count
        default: return true
        }
    }
    public var comparesImages: Bool {
        if case .similar = scope { return true }
        return false
    }
    public var bytes: Int64 { files.reduce(0) { $0 + $1.allocated } }

    public init?(report: Report, selection: Set<URL>) {
        guard !selection.isEmpty else { return nil }
        var files: [FileItem] = []
        switch report.scope {
        case .space: return nil
        case .files, .downloads: files = report.files.filter { selection.contains($0.url) }
        default: break
        }
        var keepers: [URL: FileItem] = [:]
        for group in report.groups {
            let picked = group.files.filter { selection.contains($0.url) }
            if picked.isEmpty { continue }
            guard !picked.contains(where: { report.imageConfidence[$0.url] == .possible }), group.copyProtection == nil, group.splitKeeper.map({ !selection.contains($0) }) ?? true else { return nil }
            if group.kind == .copies || group.kind == .similar {
                guard let keeper = group.files.first(where: { !selection.contains($0.url) }) else { return nil }
                for item in picked { keepers[item.url] = keeper }
            }
            files += picked
        }
        guard files.count == selection.count else { return nil }
        indexedCopies = report.duplicateIndex != nil
        scope = report.scope
        folders = report.folders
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
        folders = smart.duplicates?.folders ?? []
        self.files = files
        self.keepers = keepers
    }

    init(explorer files: [FileItem], home: URL, checks: [URL: TrashRetry.Reference]) {
        scope = .space(home)
        folders = []
        scanner = Scanner(home: home)
        self.files = files
        keepers = [:]
        retryChecks = checks
    }

    private func permits(_ file: FileItem, comparing: Bool) -> Bool {
        let parent = file.url.deletingLastPathComponent()
        if indexedCopies && !scanner.permitsExplorer(file) { return false }
        if let check = retryChecks[file.url], !check.matchesFolders() { return false }
        if case .space = scope {
            return retryChecks[file.url]?.stamp == file.stamp && scanner.permitsExplorer(file)
        }
        if scope == .cleanup && !comparing { return scanner.permitsMove(from: parent, scope: .cleanup) }
        // Moving the first file changes the directory ctime. Match its identity, not that timestamp.
        guard let folder = folders.first(where: { parent.pathComponents.starts(with: $0.url.pathComponents) }),
              let info = directoryInfo(folder.url), folder.stamp.device == info.st_dev,
              folder.stamp.inode == info.st_ino, folder.stamp.birth == info.st_birthtimespec.tv_sec,
              folder.stamp.birthNanos == info.st_birthtimespec.tv_nsec else { return false }
        return scanner.permitsMove(from: parent, scope: scope == .downloads ? .downloads : .files(folder.url))
    }

    public func moveToTrash(ignoring ignored: IgnoreList = .init(), progress: @Sendable (Int) -> Void) -> [Receipt] {
        process(ignoring: ignored, progress: progress, move: TrashRecovery.trash)
    }

    func execute(ignoring ignored: IgnoreList = .init(), progress: (Int) -> Void = { _ in }, move: (URL) throws -> Void) -> [Receipt] {
        process(ignoring: ignored, progress: progress) { try move($0); return nil }
    }

    public func moveRecording(ignoring ignored: IgnoreList, shouldStop: @Sendable () -> Bool,
                              record: @Sendable (ActivityRecord) -> Void, progress: @Sendable (Int) -> Void) -> [ActivityRecord] {
        var results = [ActivityRecord]()
        _ = process(ignoring: ignored, shouldStop: shouldStop, record: {
            let entry = ActivityRecord.file($0)
            record(entry)
            results.append(entry)
        }, progress: progress, move: TrashRecovery.trash)
        return results
    }

    func process(ignoring ignored: IgnoreList, shouldStop: () -> Bool = { false },
                 record: (Receipt) -> Void = { _ in }, progress: (Int) -> Void,
                         move: (URL) throws -> TrashRecovery?) -> [Receipt] {
        var receipts = [Receipt]()
        for file in files {
            if shouldStop() { break }
            var recovery: TrashRecovery?
            var hold: FileUseFailure?
            let error: String? = autoreleasepool {
                do {
                    guard !ignored.contains(file.url), keepers[file.url].map({ !ignored.contains($0.url) }) ?? true else {
                        return "An item is now on the Ignore List. Scan again."
                    }
                    if let keeper = keepers[file.url] {
                        guard permits(keeper, comparing: true) else {
                            return "The retained file’s folder was replaced or is no longer eligible. Scan again."
                        }
                        if !Downloads.isComplete(keeper) {
                            hold = .keeperTransferring
                            return hold?.localizedDescription
                        }
                        let matches = comparesImages
                            ? SimilarImages.matches(file, keeper)
                            : try Duplicates.identical(file, keeper)
                        guard matches else {
                            return comparesImages ? "The retained image changed or no longer matches."
                                : "The retained copy changed or its contents or extended attributes no longer match."
                        }
                    }
                    guard permits(file, comparing: keepers[file.url] != nil) else {
                        return "The folder is now excluded or inaccessible. Scan again."
                    }
                    let checkTransfer = scope != .cleanup || keepers[file.url] != nil ||
                        file.url.pathComponents.starts(with: scanner.downloadsRoot.pathComponents)
                    if checkTransfer && !Downloads.isComplete(file) {
                        hold = .transferring
                        return hold?.localizedDescription
                    }
                    guard file.isCurrent() else { return "File changed or is no longer accessible. Scan again." }
                    // Earlier moves can open later files. Never carry an idle verdict across moves.
                    do { try FileUseChecks.requireIdle(file.url, regularFile: true, shouldStop: shouldStop) }
                    catch let reason as FileUseFailure { hold = reason; return reason.localizedDescription }
                    guard file.isCurrent(), permits(file, comparing: keepers[file.url] != nil),
                          keepers[file.url].map({ $0.isCurrent() && permits($0, comparing: true) && Downloads.isComplete($0) }) ?? true
                    else { return "File or retained copy changed during the file-use check. Scan again." }
                    if checkTransfer && !Downloads.isComplete(file) { hold = .transferring; return hold?.localizedDescription }
                    do { recovery = try move(file.url) }
                    catch {
                        hold = FileUseFailure.moving(error)
                        return hold?.localizedDescription ?? error.localizedDescription
                    }
                    return nil
                } catch {
                    return error.localizedDescription
                }
            }
            let receipt = Receipt(file: file, failure: error, recovery: recovery, fileUseFailure: hold)
            receipts.append(receipt)
            record(receipt)
            if receipts.count.isMultiple(of: 10) || receipts.count == files.count { progress(receipts.count) }
        }
        return receipts
    }
}
