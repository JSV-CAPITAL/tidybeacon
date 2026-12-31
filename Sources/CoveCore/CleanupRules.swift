import AppKit
import Foundation

/// Compiled with the app. A rule can narrow an existing validator, never authorize a move by itself.
public enum CleanupRules {
    public static let revision = 6

    struct DesktopApp: Sendable {
        let folder: String
        let bundle: String

        init(_ folder: String, _ bundle: String) {
            self.folder = folder
            self.bundle = bundle
        }

        func caches(in home: URL) -> [AIStorage.AssistantCache] {
            desktopPaths.map { path, label in
                let url = home.appending(path: "Library/Application Support/\(folder)/\(path)", directoryHint: .isDirectory)
                return AIStorage.AssistantCache(url: url, label: "\(folder) · \(label)", bundle: bundle, network: false)
            }
        }
    }

    static let desktopApps: [DesktopApp] = [
        .init("Slack", "com.tinyspeck.slackmacgap"),
        .init("Code", "com.microsoft.VSCode"),
        .init("discord", "com.hnc.Discord"),
        .init("obsidian", "md.obsidian"),
        .init("Code - Insiders", "com.microsoft.VSCodeInsiders"),
        .init("Figma", "com.figma.Desktop"),
        .init("Notion", "notion.id"),
        .init("Postman", "com.postmanlabs.mac"),
        .init("GitHub Desktop", "com.github.GitHubClient")
    ]

    // These additional names require a signed installation and a recovery ticket.
    // Advanced Cleanup must bind these paths to the same owner before offering them.
    static let managerApps = desktopApps + [
        .init("Signal", "org.whispersystems.signal-desktop"),
        .init("Element", "im.riot.app"),
        .init("Zulip", "org.zulip.zulip-electron"),
        .init("Insomnia", "com.insomnia.app"),
        .init("VSCodium", "com.vscodium"),
        .init("VSCodium - Insiders", "com.vscodium.VSCodiumInsiders"),
        .init("Code - OSS", "com.visualstudio.code.oss")
    ]

    static let desktopPaths = [("GPUCache", "Graphics cache"), ("Cache/Cache_Data", "Web cache"),
                               ("Code Cache/js", "JavaScript cache"), ("Code Cache/wasm", "WebAssembly cache")]
    static func desktopApp(_ id: String) -> DesktopApp? { managerApps.first { $0.bundle == id } }

    static func running(_ id: String, check: (String) -> Bool) -> Bool {
        AIStorage.AssistantCache.running(id, check)
    }

    public static let desktopFolders = desktopApps.map(\.folder)
    private static let reserved = Set(managerApps.flatMap { [$0.folder.lowercased(), $0.bundle.lowercased()] })

    static func protects(_ url: URL, home: URL, isRunning: (String) -> Bool = {
        !NSRunningApplication.runningApplications(withBundleIdentifier: $0).isEmpty
    }) -> Bool {
        let parts = url.pathComponents
        let base = home.pathComponents.count
        guard parts.count > base + 2, parts.starts(with: home.pathComponents), parts[base] == "Library",
              ["Caches", "Logs"].contains(parts[base + 1]) else { return false }
        let owner = parts[base + 2]
        if reserved.contains(owner.lowercased()) { return true }
        // A reverse-DNS folder name can veto a cleanup. It never grants permission to remove a file.
        return owner.wholeMatch(of: /[A-Za-z0-9-]+(\.[A-Za-z0-9-]+)+/) != nil && isRunning(owner)
    }

    struct Rule: Sendable {
        let root: String
        let kind: AdvancedStorage.Kind
        let matches: @Sendable (String) -> Bool

        init(_ root: String, _ kind: AdvancedStorage.Kind, _ matches: @escaping @Sendable (String) -> Bool) {
            self.root = root
            self.kind = kind
            self.matches = matches
        }
    }

    private static let diagnostic: @Sendable (String) -> Bool = {
        $0.wholeMatch(of: /[^.].*[-_][0-9]{4}-[0-9]{2}-[0-9]{2}-[0-9]{6}.*\.(hang|spin|diag|ips\.synced)/) != nil
    }

    static let rules: [Rule] = [
        Rule("Library/Caches/Homebrew/downloads", .homebrew) { name in
            let lower = name.lowercased()
            return lower.wholeMatch(of: /[a-f0-9]{64}--.+/) != nil &&
                [".zip", ".dmg", ".pkg", ".tar.gz", ".tar.bz2", ".tar.xz", ".tar.zst", ".tgz"].contains(where: lower.hasSuffix)
        },
        Rule("Library/Caches/Homebrew/downloads", .partial) {
            $0.wholeMatch(of: /[a-f0-9]{64}--.+\.incomplete/) != nil
        },
        Rule(".npm", .npm) { $0 == "_cacache" },
        Rule(".npm/_logs", .npmLog) {
            $0.wholeMatch(of: /[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}_[0-9]{2}_[0-9]{2}_[0-9]{3}Z-debug-[0-9]+\.log/) != nil
        },
        Rule(".rustup/downloads", .partial) { $0.wholeMatch(of: /[a-f0-9]{64}\.partial/) != nil },
        Rule("Library/Caches/Yarn", .yarn) { $0 == "v6" },
        Rule(".yarn/berry/cache", .yarn) {
            $0.wholeMatch(of: /[A-Za-z0-9@._+-]+-npm-[A-Za-z0-9._+-]+-[0-9a-f]{8,}(-[0-9a-f]+)?\.zip/) != nil
        },
        Rule("Library/Caches/pnpm", .pnpm) { $0.wholeMatch(of: /metadata(-v[0-9]+(\.[0-9]+)*)?/) != nil },
        Rule("Library/Caches/pip", .pip) { ["http", "http-v2"].contains($0) },
        Rule("Library/Caches/go-build", .go) { $0.wholeMatch(of: /[a-f0-9]{2}/) != nil },
        Rule(".gradle/caches/build-cache-1", .gradle) { $0.wholeMatch(of: /[a-f0-9]{32}/) != nil },
        Rule(".gradle/.tmp", .partial) { $0.wholeMatch(of: /gradle-(download|bin)[0-9]+\.bin/) != nil },
        Rule("Library/Logs/DiagnosticReports", .diagnostics, diagnostic),
        Rule("Library/Logs/DiagnosticReports/Retired", .diagnostics, diagnostic),
        Rule("Downloads", .installer) {
            !$0.hasPrefix(".") && $0.lowercased().wholeMatch(of: /.+\.(dmg|pkg|xip)\.(crdownload|part|download|partial)/) != nil
        }
    ]

    static let byRoot = Dictionary(grouping: rules, by: \.root)
    static let cacheFolders = Set(byRoot.keys.compactMap { path in
        path.hasPrefix("Library/Caches/") ? path.split(separator: "/").dropFirst(2).first?.lowercased() : nil
    })
}
