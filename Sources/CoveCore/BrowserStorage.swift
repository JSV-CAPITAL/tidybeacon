import Darwin
import Foundation

public struct BrowserReport: Sendable {
    public let items: [ToolItem]
    public let profiles: [String: [ToolItem]]
    public let running: [String]
    public let skipped: Int
}

public struct BrowserStorage: Sendable {
    public struct Browser: Hashable, Sendable {
        public let name: String
        let folder: String
        public let bundleIDs: [String]

        public static let safari = Browser(name: "Safari", folder: "com.apple.Safari", bundleIDs: ["com.apple.Safari"])
        public var firefox: Bool { folder == "Firefox/Profiles" }

        func accepts(_ profile: String) -> Bool {
            if self == .safari { return UUID(uuidString: profile) != nil }
            if firefox {
                return profile.wholeMatch(of: /[A-Za-z0-9]{3,16}\.[A-Za-z0-9][A-Za-z0-9 ._-]{0,100}/) != nil
            }
            return profile == "Default" || profile.wholeMatch(of: /Profile [1-9][0-9]*/) != nil
        }

        var targets: [String: String] {
            // Firefox's cache index and entries must move together.
            if firefox { return ["cache2": "Web cache"] }
            return ["Cache/Cache_Data": "Web cache", "Code Cache/js": "JavaScript cache",
                    "Code Cache/wasm": "WebAssembly cache"]
        }
    }

    private static let browsers = [
        Browser(name: "Google Chrome", folder: "Google/Chrome", bundleIDs: ["com.google.Chrome"]),
        Browser(name: "Chromium", folder: "Chromium", bundleIDs: ["org.chromium.Chromium"]),
        Browser(name: "Brave", folder: "BraveSoftware/Brave-Browser", bundleIDs: ["com.brave.Browser"]),
        Browser(name: "Microsoft Edge", folder: "Microsoft Edge", bundleIDs: ["com.microsoft.edgemac"]),
        Browser(name: "Vivaldi", folder: "Vivaldi", bundleIDs: ["com.vivaldi.Vivaldi"]),
        Browser(name: "Firefox", folder: "Firefox/Profiles",
                bundleIDs: ["org.mozilla.firefox", "org.mozilla.firefoxdeveloperedition", "org.mozilla.nightly"])
    ]
    // Safari is measurement-only. Keep it out of both the scan and the move allowlist.
    public static let supported = [Browser.safari] + browsers
    private let home: URL
    var root: URL { home.appending(path: "Library/Caches", directoryHint: .isDirectory) }

    public init() { self.init(home: FileManager.default.homeDirectoryForCurrentUser) }
    init(home: URL) { self.home = home }

    // Keep Quick Cleanup from selecting individual files from these indexed caches.
    static func containsCache(_ url: URL, home: URL) -> Bool {
        let base = home.appending(path: "Library/Caches").pathComponents
        let parts = url.pathComponents
        guard parts.count > base.count, parts.starts(with: base) else { return false }
        let relative = parts.dropFirst(base.count).prefix(2).joined(separator: "/").lowercased()
        return supported.contains {
            let name = $0.folder.lowercased()
            return relative == name || relative.hasPrefix(name + "/")
        }
    }

    func safe(_ folder: URL) -> Bool {
        guard folder.isFileURL, folder.pathComponents.starts(with: root.pathComponents),
              let base = directoryInfo(root) else { return false }
        var current = folder
        while true {
            guard let info = directoryInfo(current), info.st_uid == getuid(), info.st_dev == base.st_dev,
                  info.st_flags & UInt32(SF_DATALESS | UF_IMMUTABLE | SF_IMMUTABLE) == 0,
                  metadata(current.appending(path: ".git")) == nil && errno == ENOENT else { return false }
            if current.pathComponents == root.pathComponents { return true }
            current.deleteLastPathComponent()
        }
    }

    private func permitted(_ url: URL, browser: Browser) -> Bool {
        let checked = browser.firefox ? url.appending(path: "entries", directoryHint: .isDirectory) : url
        return safe(checked) && FileManager.default.isDeletableFile(atPath: url.path)
    }

    public func scan(ignoring ignored: IgnoreList = .init(), isRunning: @Sendable (String) -> Bool) throws -> BrowserReport {
        try scan(under: nil, ignoring: ignored, isRunning: isRunning)
    }

    func scan(under rootFilter: URL?, ignoring ignored: IgnoreList, isRunning: @Sendable (String) -> Bool) throws -> BrowserReport {
        var groups = [String: [ToolItem]]()
        var running = [String]()
        var skipped = 0
        for browser in Self.browsers {
            try Task.checkCancellation()
            let folder = root.appending(path: browser.folder, directoryHint: .isDirectory)
            if let rootFilter, rootFilter != folder { continue }
            if ignored.contains(folder) { continue }
            if metadata(folder) == nil && errno == ENOENT { continue }
            if browser.bundleIDs.contains(where: isRunning) {
                running.append(browser.name)
                continue
            }
            guard safe(folder), let profiles = try? FileManager.default.contentsOfDirectory(
                at: folder, includingPropertiesForKeys: [], options: .skipsHiddenFiles
            ) else { skipped += 1; continue }
            for profile in profiles where browser.accepts(profile.lastPathComponent) {
                try Task.checkCancellation()
                guard safe(profile) else { skipped += 1; continue }
                for (path, kind) in browser.targets {
                    let url = profile.appending(path: path, directoryHint: .isDirectory)
                    if ignored.overlaps(url) { continue }
                    if metadata(url) == nil && errno == ENOENT { continue }
                    let group = "\(browser.name) · \(profile.lastPathComponent)"
                    guard permitted(url, browser: browser), let item = try ToolItem.capture(url, label: "\(group) · \(kind)")
                    else { skipped += 1; continue }
                    if (item.bytes ?? 0) > 0 { groups[group, default: []].append(item) }
                }
            }
        }
        let items = groups.values.flatMap { $0 }.sorted { ($0.bytes ?? 0) > ($1.bytes ?? 0) }
        return BrowserReport(items: items, profiles: groups, running: running, skipped: skipped)
    }

    func browser(for url: URL) -> Browser? {
        for browser in Self.browsers {
            let folder = root.appending(path: browser.folder, directoryHint: .isDirectory)
            let parts = url.pathComponents
            guard parts.starts(with: folder.pathComponents) else { continue }
            let relative = parts.dropFirst(folder.pathComponents.count)
            guard let profile = relative.first, browser.accepts(profile),
                  browser.targets[relative.dropFirst().joined(separator: "/")] != nil else { return nil }
            return browser
        }
        return nil
    }

    public func clean(_ items: [ToolItem], isRunning: @Sendable (String) -> Bool) -> [ToolReceipt] {
        clean(items, isRunning: isRunning, move: TrashRecovery.moveToTrash)
    }

    func retryCandidate(_ url: URL, isRunning: (String) -> Bool) throws -> ToolItem? {
        guard let browser = browser(for: url), !browser.bundleIDs.contains(where: isRunning),
              permitted(url, browser: browser) else { return nil }
        let relative = url.pathComponents.dropFirst(root.appending(path: browser.folder).pathComponents.count)
        guard let profile = relative.first, let kind = browser.targets[relative.dropFirst().joined(separator: "/")],
              let item = try ToolItem.capture(url, label: "\(browser.name) · \(profile) · \(kind)"),
              (item.bytes ?? 0) > 0 else { return nil }
        return item
    }

    func clean(_ items: [ToolItem], isRunning: (String) -> Bool, move: (URL) throws -> URL?) -> [ToolReceipt] {
        items.map { item in
            guard let browser = browser(for: item.url), permitted(item.url, browser: browser), item.isCurrent()
            else { return ToolReceipt(item: item, failure: "Cache changed or is unavailable. Scan again.") }
            guard !browser.bundleIDs.contains(where: isRunning) else {
                return ToolReceipt(item: item, failure: "Quit \(browser.name) before clearing this cache.",
                                   fileUseFailure: .browserRunning)
            }
            do {
                try FileUseChecks.requireIdle(item.url)
                guard permitted(item.url, browser: browser), item.isCurrent() else { return .held(item, .unverified) }
                guard !browser.bundleIDs.contains(where: isRunning) else { return .held(item, .browserRunning) }
                try FileUseChecks.checkCancellation()
                let receipt = try TrashRecovery.recordFolder(item, home: home, move: move)
                return ToolReceipt(item: item, failure: nil, recovery: receipt)
            } catch let reason as FileUseFailure {
                return .held(item, reason)
            } catch {
                if let reason = FileUseFailure.moving(error) { return .held(item, reason) }
                return ToolReceipt(item: item, failure: error.localizedDescription)
            }
        }
    }
}
