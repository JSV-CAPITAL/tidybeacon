import Foundation

/// Optional, advisory release metadata. No installer, script or URL from a response is opened.
public struct AppRelease: Sendable {
    public let source: String
    public let version: String
    public let minimumSystem: String?
    public let destination: URL
    public let notes: String?
    let notesURL: URL?
    static let sizeLimit = 1_048_576
    public static var publisherNames: [String] { sources.values.map(\.name).sorted() }

    var requiresNewerSystem: Bool {
        guard let minimumSystem, let required = AppVersion(minimumSystem) else { return false }
        let os = ProcessInfo.processInfo.operatingSystemVersion
        guard let current = AppVersion("\(os.majorVersion).\(os.minorVersion).\(os.patchVersion)") else { return true }
        return current < required
    }

    // The Homebrew receipt and checksum checks remain mandatory. A conflicting release vetoes automation.
    func allows(_ update: BrewUpdate, for app: InstalledApp) -> Bool {
        guard !requiresNewerSystem, let next = update.latest.split(separator: ",").first,
              let current = AppVersion(app.version),
              let offered = AppVersion(version) else { return false }
        return offered == AppVersion(String(next)) && current < offered
    }

    private struct Publisher: Sendable {
        enum Format { case sparkle, chrome, firefox, code }
        let name: String
        let format: Format
        let endpoint: String
        let website: String
        let notes: String
    }

    #if arch(arm64)
    private static let platform = "mac_arm64"
    #else
    private static let platform = "mac"
    #endif

    // Match both the stable product name and bundle ID. Never read a feed address from the app.
    private static let sources: [String: Publisher] = [
        "com.knollsoft.Rectangle": .init(name: "Rectangle", format: .sparkle,
            endpoint: "rectangleapp.com/downloads/updates.xml", website: "rectangleapp.com",
            notes: "github.com/rxhanson/Rectangle/releases"),
        "com.colliderli.iina": .init(name: "IINA", format: .sparkle, endpoint: "iina.io/appcast.xml",
            website: "iina.io", notes: "github.com/iina/iina/releases"),
        "com.googlecode.iterm2": .init(name: "iTerm", format: .sparkle, endpoint: "iterm2.com/appcasts/final_modern.xml",
            website: "iterm2.com", notes: "iterm2.com/downloads.html"),
        "com.microsoft.VSCode": .init(name: "Visual Studio Code", format: .code,
            endpoint: "update.code.visualstudio.com/api/releases/stable", website: "code.visualstudio.com",
            notes: "code.visualstudio.com/updates/archive"),
        "org.mozilla.firefox": .init(name: "Firefox", format: .firefox,
            endpoint: "product-details.mozilla.org/1.0/firefox_versions.json", website: "www.mozilla.org/firefox/",
            notes: "www.mozilla.org/firefox/releases/"),
        "com.google.Chrome": .init(name: "Google Chrome", format: .chrome,
            endpoint: "versionhistory.googleapis.com/v1/chrome/platforms/\(platform)/channels/stable/versions?page_size=1",
            website: "www.google.com/chrome/", notes: "chromereleases.googleblog.com/")
    ]

    private static var country: String {
        guard let region = Locale.current.region?.identifier, region.wholeMatch(of: /[A-Z]{2}/) != nil else { return "us" }
        return region.lowercased()
    }

    static func check(_ apps: [InstalledApp], store: Bool, publishers: Bool,
                      fetch: @escaping @Sendable (URL) async throws -> Data) async throws
        -> (releases: [URL: Self], missed: Int) {
        var storeIDs = [String: [URL]](), direct = [String: [URL]]()
        for app in apps {
            try Task.checkCancellation()
            let id = app.bundleID
            let folder = app.url.appending(path: "Contents/_MASReceipt", directoryHint: .isDirectory)
            if let receipt = metadata(folder.appending(path: "receipt")) {
                guard store, id.utf8.count <= 255, directoryInfo(folder) != nil,
                      receipt.st_mode & S_IFMT == S_IFREG, receipt.st_size > 0 else { continue }
                storeIDs[id, default: []].append(app.url)
            } else if publishers, let publisher = sources[id], publisher.name == app.name {
                direct[id, default: []].append(app.url)
            }
        }
        let ids = storeIDs.keys.sorted()
        let expected = storeIDs.count + direct.count
        let region = country
        // Bound request count and query length even with an unusually large app inventory.
        return try await withThrowingTaskGroup(of: [String: Self].self) { group in
            for start in stride(from: 0, to: min(96, ids.count), by: 6) {
                let batch = Array(ids[start..<min(start + 6, ids.count)])
                guard let url = URL(string: "https://itunes.apple.com/lookup?bundleId=\(batch.joined(separator: ","))&entity=macSoftware&country=\(region)") else { continue }
                group.addTask {
                    guard let data = try? await fetch(url) else { return [:] }
                    return storeListings(data, ids: batch, region: region)
                }
            }
            for id in direct.keys {
                guard let publisher = sources[id], let url = URL(string: "https://" + publisher.endpoint) else { continue }
                group.addTask {
                    guard let data = try? await fetch(url), let release = publisherRelease(data, id: id) else { return [:] }
                    return [id: release]
                }
            }
            var result = [URL: Self]()
            var matched = 0
            for try await entries in group {
                try Task.checkCancellation()
                for (id, release) in entries {
                    let paths = release.source == "App Store" ? storeIDs[id] : direct[id]
                    for path in paths ?? [] { result[path] = release }
                    matched += 1
                }
            }
            try Task.checkCancellation()
            return (result, expected - matched)
        }
    }

    static func storeListings(_ data: Data, ids: [String], region: String) -> [String: Self] {
        struct Response: Decodable {
            struct Item: Decodable {
                let bundleId, kind, version: String
                let trackId: UInt64
                let minimumOsVersion, releaseNotes: String?
            }
            let results: [Item]
        }
        guard data.count <= sizeLimit, region.wholeMatch(of: /[a-z]{2}/) != nil,
              let response = try? JSONDecoder().decode(Response.self, from: data) else { return [:] }
        let listings = Dictionary(grouping: response.results.filter { $0.kind == "mac-software" }, by: \.bundleId)
        var releases = [String: Self]()
        for id in ids {
            guard let group = listings[id], group.count == 1, let item = group.first,
                  item.trackId > 0, AppVersion(item.version) != nil,
                  item.minimumOsVersion.map({ AppVersion($0) != nil }) != false,
                  let page = URL(string: "https://apps.apple.com/\(region)/app/id\(item.trackId)") else { continue }
            let notes = item.releaseNotes?.trimmingCharacters(in: .whitespacesAndNewlines)
            releases[id] = Self(source: "App Store", version: item.version, minimumSystem: item.minimumOsVersion,
                                destination: page, notes: notes?.isEmpty == false ? notes.map { String($0.prefix(4000)) } : nil,
                                notesURL: page)
        }
        return releases
    }

    static func publisherRelease(_ data: Data, id: String) -> Self? {
        guard data.count <= sizeLimit, let publisher = sources[id],
              let page = URL(string: "https://" + publisher.website) else { return nil }
        var version: String?
        var minimum: String?
        switch publisher.format {
        case .sparkle:
            guard let latest = appcast(data) else { return nil }
            (version, minimum) = latest
        case .code:
            version = (try? JSONDecoder().decode([String].self, from: data))?.first
        case .firefox:
            let info = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            version = info?["LATEST_FIREFOX_VERSION"] as? String
        case .chrome:
            let info = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            version = (info?["versions"] as? [[String: String]])?.first?["version"]
        }
        guard let version, AppVersion(version) != nil else { return nil }
        return Self(source: publisher.format == .sparkle ? "Sparkle" : "Publisher", version: version,
                    minimumSystem: minimum, destination: page, notes: nil, notesURL: URL(string: "https://" + publisher.notes))
    }

    private static func appcast(_ data: Data) -> (String, String?)? {
        guard let xml = String(data: data, encoding: .utf8), !xml.contains("\0"),
              !xml.contains("<!DOCTYPE"), !xml.contains("<!ENTITY"),
              let doc = try? XMLDocument(xmlString: xml, options: .nodeLoadExternalEntitiesNever),
              let root = doc.rootElement(), root.name == "rss",
              let channel = root.elements(forName: "channel").first else { return nil }
        var newest: (version: AppVersion, display: String, minimum: String?)?
        for item in channel.elements(forName: "item") {
            guard let enclosure = item.elements(forName: "enclosure").first else { continue }
            func field(_ key: String) -> String? {
                let name = "sparkle:" + key
                let value = item.children?.first { $0.name == name } ?? enclosure.attributes?.first { $0.name == name }
                return value?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            guard field("channel") == nil, field("maximumSystemVersion") == nil, field("deltaFrom") == nil,
                  field("os").map({ $0 == "macos" }) != false,
                  let text = field("shortVersionString") ?? field("version"), text.contains("."),
                  let version = AppVersion(text), newest.map({ version > $0.version }) ?? true else { continue }
            let minimum = field("minimumSystemVersion")
            guard minimum.map({ AppVersion($0) != nil }) != false else { continue }
            newest = (version, text, minimum)
        }
        return newest.map { ($0.display, $0.minimum) }
    }
}
