import Darwin
import Foundation

public struct MailDownloadReport: Sendable {
    public let items: [ToolItem]
    public let skipped: Int
    public let running: Bool
    public let unavailable: Bool
}

public struct MailDownloads: Sendable {
    private let home: URL
    private let root: URL
    private let now: @Sendable () -> Date
    private static let mail = "com.apple.mail"

    public init() { self.init(home: FileManager.default.homeDirectoryForCurrentUser) }

    init(home: URL, now: @escaping @Sendable () -> Date = { .now }) {
        self.home = home
        self.now = now
        root = home.appending(path: "Library/Containers/com.apple.mail/Data/Library/Mail Downloads", directoryHint: .isDirectory)
    }

    private func safeRoot(_ info: stat) -> Bool {
        info.st_uid == getuid() && info.st_dev == directoryInfo(home)?.st_dev
            && info.st_flags & UInt32(SF_DATALESS | UF_IMMUTABLE | SF_IMMUTABLE) == 0
            && metadata(root.appending(path: ".git")) == nil && errno == ENOENT
    }

    private func inspect(_ folder: URL, device: dev_t) throws -> ToolItem? {
        let cutoff = now().timeIntervalSince1970 - 30 * 86_400
        func old(_ info: stat) -> Bool {
            // Sender-supplied modification dates can predate a new download.
            let birth = info.st_birthtimespec.tv_sec
            return birth > 0 && Double(max(birth, info.st_mtimespec.tv_sec, info.st_ctimespec.tv_sec)) < cutoff
        }
        guard folder.deletingLastPathComponent().pathComponents == root.pathComponents,
              UUID(uuidString: folder.lastPathComponent) != nil,
              let dir = directoryInfo(folder), dir.st_uid == getuid(), dir.st_dev == device, old(dir),
              dir.st_flags & UInt32(SF_DATALESS | UF_HIDDEN | UF_IMMUTABLE | SF_IMMUTABLE) == 0,
              let entries = try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: []),
              entries.count == 1, let url = entries.first, !url.lastPathComponent.hasPrefix("."),
              let info = metadata(url), info.st_dev == device, old(info),
              let file = FileItem(url, info: info), file.allocated > 0, Downloads.category(of: file) != .other,
              FileManager.default.isDeletableFile(atPath: url.path),
              let item = try ToolItem.capture(url, label: url.lastPathComponent),
              file.isCurrent(), let end = directoryInfo(folder), Stamp(end) == Stamp(dir) else { return nil }
        return item
    }

    func retryCandidate(_ url: URL, ignoring ignored: IgnoreList, isRunning: (String) -> Bool) throws -> ToolItem? {
        let folder = url.deletingLastPathComponent()
        guard !isRunning(Self.mail), !ignored.overlaps(folder), let info = directoryInfo(root), safeRoot(info) else { return nil }
        return try inspect(folder, device: info.st_dev)
    }

    public func scan(ignoring ignored: IgnoreList = .init(),
                     isRunning: @Sendable (String) -> Bool) throws -> MailDownloadReport {
        try Task.checkCancellation()
        let running = isRunning(Self.mail)
        if running || ignored.contains(root) {
            return MailDownloadReport(items: [], skipped: 0, running: running, unavailable: false)
        }
        guard let info = directoryInfo(root) else {
            return MailDownloadReport(items: [], skipped: 0, running: false, unavailable: errno != ENOENT)
        }
        guard safeRoot(info),
              let folders = try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: []) else {
            return MailDownloadReport(items: [], skipped: 0, running: false, unavailable: true)
        }
        var items = [ToolItem]()
        var skipped = 0
        for folder in folders {
            try Task.checkCancellation()
            if ignored.overlaps(folder) { continue }
            guard let item = try inspect(folder, device: info.st_dev) else { skipped += 1; continue }
            items.append(item)
        }
        try Task.checkCancellation()
        return MailDownloadReport(items: items.sorted { ($0.bytes ?? 0) > ($1.bytes ?? 0) },
                                  skipped: skipped, running: false, unavailable: false)
    }

    public func clean(_ items: [ToolItem], isRunning: @Sendable (String) -> Bool) -> [ToolReceipt] {
        clean(items, isRunning: isRunning, move: TrashRecovery.trash)
    }

    func clean(_ items: [ToolItem], isRunning: (String) -> Bool,
               move: (URL) throws -> TrashRecovery?) -> [ToolReceipt] {
        items.map { item in
            let folder = item.url.deletingLastPathComponent()
            let failure = ToolReceipt(item: item, failure: "Download changed or unavailable. Quit Mail and any editors, then rescan.")
            guard !Task.isCancelled, !isRunning(Self.mail), let info = directoryInfo(root), safeRoot(info),
                  (try? inspect(folder, device: info.st_dev)) == item else { return failure }
            do {
                try FileUseChecks.requireIdle(folder)
                guard !isRunning(Self.mail), (try? inspect(folder, device: info.st_dev)) == item else { return failure }
                try FileUseChecks.checkCancellation()
                return ToolReceipt(item: item, failure: nil, recovery: try move(item.url))
            } catch let reason as FileUseFailure {
                return .held(item, reason)
            } catch { return ToolReceipt(item: item, failure: error.localizedDescription) }
        }
    }
}
