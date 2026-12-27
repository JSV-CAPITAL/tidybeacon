import Foundation

struct AppVersion: Comparable, Sendable {
    private var parts = [UInt64]()

    init?(_ string: String) {
        guard !string.isEmpty, string.utf8.count <= 128 else { return nil }
        for part in string.split(separator: ".", omittingEmptySubsequences: false) {
            guard parts.count < 8, part.utf8.allSatisfy({ (48...57).contains($0) }),
                  let number = UInt64(part) else { return nil }
            parts.append(number)
        }
        while parts.last == 0 { parts.removeLast() }
    }

    static func < (lhs: Self, rhs: Self) -> Bool {
        lhs.parts.lexicographicallyPrecedes(rhs.parts)
    }
}

public struct CatalogMatch: Identifiable, Sendable {
    public enum Status: Sendable { case newer, noNewer, appStore, unknown }
    public var id: URL { app.url }
    public let app: InstalledApp
    public let status: Status
    public let latest: String?
    public let token: String?

    // Catalog content cannot supply an installer, command or arbitrary destination.
    public var releaseURL: URL? {
        guard let token else { return nil }
        return URL(string: "https://formulae.brew.sh/cask/" + token)
    }

    public var publisherURL: URL? {
        guard let token, let site = Self.sites[token] else { return nil }
        return URL(string: "https://" + site)
    }

    private static let sites = [
        "1password": "1password.com/downloads/mac", "affinity": "www.affinity.studio",
        "aldente": "apphousekitchen.com", "arc": "arc.net", "brave-browser": "brave.com",
        "chatgpt": "chatgpt.com/download", "claude": "claude.com/download", "codexbar": "codexbar.app",
        "discord": "discord.com/download",
        "docker-desktop": "www.docker.com/products/docker-desktop", "dropbox": "www.dropbox.com",
        "figma": "www.figma.com/downloads", "firefox": "www.mozilla.org/firefox/",
        "github": "desktop.github.com", "google-chrome": "www.google.com/chrome/",
        "granola": "www.granola.ai", "iterm2": "iterm2.com", "linear": "linear.app",
        "notion": "www.notion.com/desktop", "obsidian": "obsidian.md", "ollama-app": "ollama.com",
        "opencode-desktop": "opencode.ai", "postman": "www.postman.com", "raycast": "www.raycast.com",
        "rectangle": "rectangleapp.com", "signal": "signal.org/download", "slack": "slack.com/downloads/mac",
        "spotify": "www.spotify.com", "sublime-text": "www.sublimetext.com", "superwhisper": "superwhisper.com",
        "surfshark": "surfshark.com", "telegram": "macos.telegram.org", "tinycast": "tinycast.dev",
        "visual-studio-code": "code.visualstudio.com", "vlc": "www.videolan.org/vlc/",
        "whatsapp": "www.whatsapp.com/download", "zed": "zed.dev"
    ]
}

public struct AppCatalog: Sendable {
    private let fetch: @Sendable () async throws -> Data
    var fetchRelease: @Sendable (URL) async throws -> Data = Self.downloadRelease
    public init() { fetch = Self.download }
    init(fetch: @escaping @Sendable () async throws -> Data) { self.fetch = fetch }

    public func check(_ apps: [InstalledApp]) async throws -> [CatalogMatch] {
        try Task.checkCancellation()
        let data = try await fetch()
        return try Self.match(apps, data: data)
    }

    private final class NoRedirect: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }

    static func session(timeout: TimeInterval) -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = timeout
        config.timeoutIntervalForResource = timeout * 2
        config.httpShouldSetCookies = false
        config.urlCredentialStorage = nil
        config.urlCache = nil
        return URLSession(configuration: config, delegate: NoRedirect(), delegateQueue: nil)
    }

    private static func downloadRelease(_ url: URL) async throws -> Data {
        try await download(url, limit: AppRelease.sizeLimit, timeout: 10)
    }

    static func download(_ url: URL, limit: Int, timeout: TimeInterval) async throws -> Data {
        let session = session(timeout: timeout)
        defer { session.invalidateAndCancel() }
        let (bytes, response) = try await session.bytes(from: url)
        guard (response as? HTTPURLResponse)?.statusCode == 200, response.url == url,
              response.expectedContentLength <= limit else { throw URLError(.badServerResponse) }
        var data = Data()
        for try await byte in bytes {
            guard data.count < limit else { throw URLError(.dataLengthExceedsMaximum) }
            data.append(byte)
        }
        return data
    }

    private static func download() async throws -> Data {
        let session = session(timeout: 30)
        defer { session.invalidateAndCancel() }
        let url = URL(string: "https://formulae.brew.sh/api/cask.json")!
        let (data, response) = try await session.data(from: url)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
        return data
    }

    static func match(_ apps: [InstalledApp], data: Data) throws -> [CatalogMatch] {
        typealias Object = [String: Any]
        try Task.checkCancellation()
        guard data.count <= 64 * 1024 * 1024,
              let entries = try JSONSerialization.jsonObject(with: data) as? [Object], !entries.isEmpty
        else { throw URLError(.cannotParseResponse) }
        let byName = Dictionary(grouping: apps) { $0.url.lastPathComponent.lowercased() }
        var candidates = [URL: [(token: String, version: String)]]()
        for entry in entries {
            try Task.checkCancellation()
            guard entry["tap"] as? String == "homebrew/cask",
                  entry["disabled"] as? Bool == false, entry["deprecated"] as? Bool == false,
                  let token = entry["token"] as? String, token.wholeMatch(of: /[a-z0-9][a-z0-9-]{0,99}/) != nil,
                  let version = entry["version"] as? String,
                  let artifacts = entry["artifacts"] as? [Object] else { continue }
            let products = artifacts.filter { $0["app"] != nil }
            guard products.count == 1, let product = products.first,
                  let target = (product["target"] as? String) ?? (product["app"] as? [String])?.first,
                  let matches = byName[(target as NSString).lastPathComponent.lowercased()] else { continue }
            for app in matches {
                // Require independent bundle-ID evidence as well as the product name.
                let id = app.bundleID.lowercased()
                let identified = artifacts.contains { artifact in
                    let quit = (artifact["uninstall"] as? [Object])?.first?["quit"]
                    let ids = (quit as? [String]) ?? [quit as? String ?? ""]
                    if ids.contains(where: { $0.lowercased() == id }) { return true }
                    let paths = (artifact["zap"] as? [Object])?.first?["trash"] as? [String] ?? []
                    return paths.contains { $0.lowercased() == "~/library/preferences/\(id).plist" }
                }
                if identified { candidates[app.url, default: []].append((token, version)) }
            }
        }

        return apps.map { app in
            let receipt = app.url.appending(path: "Contents/_MASReceipt/receipt")
            if metadata(receipt) != nil {
                return CatalogMatch(app: app, status: .appStore, latest: nil, token: nil)
            }
            guard let list = candidates[app.url], list.count == 1, let item = list.first,
                  let latest = item.version.split(separator: ",", omittingEmptySubsequences: false).first,
                  let installed = AppVersion(app.version), let offered = AppVersion(String(latest)) else {
                return CatalogMatch(app: app, status: .unknown, latest: nil, token: nil)
            }
            return CatalogMatch(app: app, status: installed < offered ? .newer : .noNewer,
                                latest: String(latest), token: item.token)
        }
    }
}
