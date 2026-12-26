import Darwin
import Foundation

/// Allocation estimates only. No site names, record contents or cleanup candidates leave this scan.
public struct BrowserFootprint: Sendable {
    public fileprivate(set) var sizes: [String: Int64] = [:]
    public fileprivate(set) var skipped = 0
}

extension BrowserStorage {
    private enum Store: String {
        case sites = "Website data"
        case caches = "Caches"
        case cookies = "Cookies"
        case history = "History"
        case downloads = "Download list"
        case places = "History and bookmarks"
        case chromeHistory = "History and download list"
    }

    public func measure(_ browser: Browser, ignoring ignored: IgnoreList) throws -> BrowserFootprint {
        let library = root.deletingLastPathComponent()
        var report = BrowserFootprint()

        func record(_ base: URL, _ profile: String, _ targets: [(String, Store)]) throws {
            for (path, category) in targets {
                try Task.checkCancellation()
                let url = base.appending(path: path, directoryHint: .notDirectory)
                if ignored.overlaps(url) { report.skipped += 1; continue }
                guard let parent = directoryInfo(url.deletingLastPathComponent()), let info = metadata(url) else {
                    if errno != ENOENT { report.skipped += 1 }
                    continue
                }
                let label = "\(profile) · \(category.rawValue)"
                let folder = category == .sites || category == .caches
                guard info.st_mode & S_IFMT == (folder ? S_IFDIR : S_IFREG), info.st_dev == parent.st_dev,
                      info.st_uid == getuid(), let size = try ToolItem.allocatedSize(url),
                      let total = CleanupOutcome.total([report.sizes[label] ?? 0, size])
                else { report.skipped += 1; continue }
                report.sizes[label] = total
            }
        }

        let folder: URL
        if browser == .safari {
            let container = library.appending(path: "Containers/com.apple.Safari/Data/Library", directoryHint: .isDirectory)
            try record(library, "All profiles", [("Caches/com.apple.Safari", .caches),
                                                  ("WebKit/com.apple.Safari/WebsiteData", .sites)])
            try record(container, "All profiles", [("Caches/com.apple.Safari", .caches),
                                                   ("WebKit/WebsiteData", .sites),
                                                   ("Cookies/Cookies.binarycookies", .cookies)])
            try record(library, "Default", [("Safari/History.db", .history), ("Safari/History.db-wal", .history),
                                             ("Safari/Downloads.plist", .downloads)])
            folder = container.appending(path: "Safari/Profiles", directoryHint: .isDirectory)
        } else {
            folder = library.appending(path: "Application Support/\(browser.folder)", directoryHint: .isDirectory)
        }

        if ignored.contains(folder) { report.skipped += 1; return report }
        guard let info = directoryInfo(folder) else {
            if errno != ENOENT { report.skipped += 1 }
            return report
        }
        guard info.st_uid == getuid(), info.st_flags & UInt32(SF_DATALESS) == 0,
              let profiles = try? FileManager.default.contentsOfDirectory(
                at: folder, includingPropertiesForKeys: [], options: .skipsHiddenFiles
              ) else { report.skipped += 1; return report }
        for profile in profiles where browser.accepts(profile.lastPathComponent) {
            try Task.checkCancellation()
            guard !ignored.contains(profile), let info = directoryInfo(profile), info.st_uid == getuid(),
                  info.st_flags & UInt32(SF_DATALESS) == 0 else { report.skipped += 1; continue }
            if browser == .safari {
                try record(profile, profile.lastPathComponent, [
                    ("History.db", .history), ("History.db-wal", .history), ("Downloads.plist", .downloads)
                ])
            } else if browser.firefox {
                try record(profile, profile.lastPathComponent, [
                    ("cookies.sqlite", .cookies), ("cookies.sqlite-wal", .cookies),
                    ("storage/default", .sites), ("places.sqlite", .places), ("places.sqlite-wal", .places)
                ])
            } else {
                try record(profile, profile.lastPathComponent, [
                    ("Cookies", .cookies), ("Network/Cookies", .cookies),
                    ("Local Storage", .sites), ("IndexedDB", .sites),
                    ("History", .chromeHistory), ("History-wal", .chromeHistory)
                ])
            }
        }
        return report
    }
}

extension Scanner {
    public func recentDocuments() throws -> [URL: Date] {
        try recentDocuments(read: spotlightLastUse)
    }

    func recentDocuments(read: (URL) -> Date?) throws -> [URL: Date] {
        let folder = home.appending(path: "Documents", directoryHint: .isDirectory)
        guard !ignored.contains(folder) else { return [:] }
        guard allowed(folder), directoryInfo(folder)?.st_uid == getuid()
        else { throw CocoaError(.fileReadNoPermission) }
        let urls = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [], options: .skipsHiddenFiles)
        var report = Report(scope: .files(folder), home: home)
        for url in urls {
            try Task.checkCancellation()
            if !ignored.contains(url), let file = FileItem.capture(url) { report.files.append(file) }
        }
        return try FileQuery.lastUseDates(in: report, read: read)
    }
}
