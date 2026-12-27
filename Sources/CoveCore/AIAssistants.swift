import Darwin
import Foundation

extension AIStorage {
    struct AssistantCache {
        let url: URL
        let label: String
        let bundle: String
        let network: Bool

        func running(_ check: (String) -> Bool) -> Bool {
            ["", ".helper", ".launcher", ".helper.Renderer", ".helper.GPU", ".helper.Plugin"]
                .contains { check(bundle + $0) }
        }
    }

    private static let assistants = [
        ("Codex", "com.openai.codex", [".codex/log", ".codex/tmp"]),
        ("Claude", "com.anthropic.claudefordesktop", [".claude/debug", ".claude/cache"]),
        ("Cursor", "com.todesktop.230313mzl4w4u92", ["Library/Application Support/Cursor/logs"]),
        // Gemini CLI also stores chat sessions under tmp. Never clean the CLI tree.
        ("Gemini", "com.google.GeminiMacOS", [".gemini/tmp"])
    ]

    static func reserved(_ url: URL, home: URL) -> Bool {
        let parts = url.pathComponents
        let base = home.pathComponents.count
        guard parts.count >= base + 3, parts[base] == "Library",
              ["Logs", "Caches"].contains(parts[base + 1]) else { return false }
        let name = parts[base + 2].lowercased()
        return assistants.contains { name == $0.0.lowercased() || name == $0.1.lowercased() }
    }

    private var assistantCaches: [AssistantCache] {
        var caches = [AssistantCache]()
        for (name, bundle, _) in Self.assistants {
            let folder = home.appending(path: "Library/Caches/\(bundle)", directoryHint: .isDirectory)
            caches.append(AssistantCache(url: folder, label: "\(name) · Network cache", bundle: bundle, network: true))
            if name == "Gemini" { continue }
            for (path, description) in [("Cache/Cache_Data", "Web cache"), ("Code Cache/js", "JavaScript cache"),
                                        ("Code Cache/wasm", "WebAssembly cache"), ("GPUCache", "Graphics cache")] {
                let url = home.appending(path: "Library/Application Support/\(name)/\(path)", directoryHint: .isDirectory)
                caches.append(AssistantCache(url: url, label: "\(name) · \(description)", bundle: bundle, network: false))
            }
        }
        return caches
    }

    func assistantCache(at url: URL) -> AssistantCache? {
        assistantCaches.first { $0.url == url }
    }

    func inspectCache(_ cache: AssistantCache) throws -> ToolItem? {
        let dir = cache.url
        guard let info = directoryInfo(dir), FileManager.default.isDeletableFile(atPath: dir.path),
              let entries = children(dir) else { return nil }
        let marker = cache.network ? "Cache.db" : "index"
        guard entries.contains(where: { $0.lastPathComponent == marker }) else { return nil }
        for entry in entries {
            try Task.checkCancellation()
            let name = entry.lastPathComponent
            if name == (cache.network ? "fsCachedData" : "index-dir") {
                guard let files = children(entry) else { return nil }
                for file in files {
                    try Task.checkCancellation()
                    guard FileItem.capture(file) != nil,
                          cache.network ? UUID(uuidString: file.lastPathComponent) != nil : file.lastPathComponent == "the-real-index"
                    else { return nil }
                }
            } else {
                guard let raw = metadata(entry), raw.st_mode & S_IFMT == S_IFREG else { return nil }
                if cache.network {
                    guard ["Cache.db", "Cache.db-wal", "Cache.db-shm"].contains(name) else { return nil }
                } else if name != marker, name.wholeMatch(of: /([0-9a-f]{16}_[01s]|data_[0-3]|f_[0-9a-f]{6})/) == nil {
                    return nil
                }
            }
        }
        let cutoff = now().timeIntervalSince1970 - 30 * 86_400
        let item = try ToolItem.capture(dir, label: cache.label) { stat in
            let type = stat.st_mode & S_IFMT
            return stat.st_uid == getuid() && (type == S_IFDIR || (type == S_IFREG && stat.st_nlink == 1))
                && stat.st_birthtimespec.tv_sec > 0
                && Double(max(stat.st_birthtimespec.tv_sec, stat.st_ctimespec.tv_sec, stat.st_mtimespec.tv_sec)) < cutoff
        }
        guard let current = directoryInfo(dir), Stamp(current) == Stamp(info), (item?.bytes ?? 0) > 0 else { return nil }
        return item
    }

    public func assistantFiles(ignoring ignored: IgnoreList = .init(), isRunning: @Sendable (String) -> Bool) throws
        -> (items: [ToolItem], protected: [ToolItem], skipped: Int) {
        var items = [ToolItem]()
        var protected = [ToolItem]()
        var skipped = 0
        func measure(_ url: URL, label: String) throws {
            guard !ignored.overlaps(url) else { return }
            if metadata(url) == nil && errno == ENOENT { return }
            guard safe(url), let size = try ToolItem.allocatedSize(url)
            else { skipped += 1; return }
            if size > 0 { protected.append(ToolItem(url: url, bytes: size, label: label)) }
        }
        for cache in assistantCaches {
            try Task.checkCancellation()
            let url = cache.url
            if ignored.overlaps(url) || (metadata(url) == nil && errno == ENOENT) { continue }
            if !cache.running(isRunning), let item = try inspectCache(cache) {
                items.append(item)
            } else {
                try measure(url, label: cache.label)
            }
        }
        for (name, bundle, other) in Self.assistants {
            for path in other + ["Library/Logs/\(name)", "Library/Logs/\(bundle)"] {
                try Task.checkCancellation()
                let url = home.appending(path: path, directoryHint: .isDirectory)
                try measure(url, label: "\(name) · \(url.lastPathComponent)")
            }
        }
        return (items.sorted { ($0.bytes ?? 0) > ($1.bytes ?? 0) },
                protected.sorted { ($0.bytes ?? 0) > ($1.bytes ?? 0) }, skipped)
    }
}
