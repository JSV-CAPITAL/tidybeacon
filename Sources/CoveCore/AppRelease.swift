import CryptoKit
import Foundation

/// Advisory metadata. Only a separately verified publisher package can enter the install queue.
public struct AppRelease: Sendable {
    public let source: String
    public let version: String
    public let minimumSystem: String?
    public let destination: URL
    public let notes: String?
    let notesURL: URL?
    private(set) var receipt: Stamp?
    private(set) var package: PublisherPackage?
    private(set) var publisherUpgrade: PublisherUpdate?
    private(set) var publisherBlock: String?
    static let sizeLimit = 1_048_576
    public static var publisherNames: [String] { sources.values.map(\.name).sorted() }

    // Consent covers the built-in list and destinations, independently of the user's installed apps.
    public static let publisherScope: String = {
        let list = sources.map { "\($0.key)|\($0.value.name)|\($0.value.endpoint)" }.sorted().joined(separator: "\n")
        return "publisher." + Data(SHA256.hash(data: Data(list.utf8))).base64EncodedString()
    }()

    public static func needsPublisherReview(_ choices: [String]?) -> Bool {
        guard let choices, !choices.contains(publisherScope) else { return false }
        return choices.contains { $0 == "publisher" || $0.hasPrefix("publisher.") }
    }

    var requiresNewerSystem: Bool {
        minimumSystem.map { !Self.supportsSystem($0) } ?? false
    }

    static func supportsSystem(_ minimum: String) -> Bool {
        let os = ProcessInfo.processInfo.operatingSystemVersion
        guard let required = AppVersion(minimum),
              let current = AppVersion("\(os.majorVersion).\(os.minorVersion).\(os.patchVersion)") else { return false }
        return current >= required
    }

    // The Homebrew receipt and checksum checks remain mandatory. A conflicting release vetoes automation.
    func allows(_ update: BrewUpdate, for app: InstalledApp) -> Bool {
        guard !requiresNewerSystem, let next = update.latest.split(separator: ",").first,
              let current = AppVersion(app.version),
              let offered = AppVersion(version) else { return false }
        return offered == AppVersion(String(next)) && current < offered
    }

    private struct Publisher: Sendable {
        enum Format { case sparkle, chrome, firefox, code, github }
        let name: String
        let format: Format
        let endpoint: String
        let website: String
        let notes: String?
    }

    #if arch(arm64)
    private static let platform = "mac_arm64"
    private static let vlc = "arm64"
    #else
    private static let platform = "mac"
    private static let vlc = "intel64"
    #endif

    // Match both the stable product name and bundle ID. Never read a feed address from the app.
    private static let sources: [String: Publisher] = [
        "org.m0k.transmission": .init(name: "Transmission", format: .sparkle, endpoint: "transmissionbt.com/appcast.xml",
            website: "transmissionbt.com", notes: "github.com/transmission/transmission/releases"),
        "ch.sudo.cyberduck": .init(name: "Cyberduck", format: .sparkle, endpoint: "version.cyberduck.io/changelog.rss",
            website: "cyberduck.io", notes: "cyberduck.io/changelog"),
        "org.videolan.vlc": .init(name: "VLC", format: .sparkle,
            endpoint: "update.videolan.org/vlc/sparkle/vlc-\(vlc).xml",
            website: "www.videolan.org/vlc/", notes: "www.videolan.org/developers/vlc-branch/NEWS"),
        "eu.exelban.Stats": .init(name: "Stats", format: .github,
            endpoint: "api.github.com/repos/exelban/stats/releases/latest", website: "github.com/exelban/stats",
            notes: "github.com/exelban/stats/releases"),
        PublisherPackage.monitorControl.bundleID: .init(name: PublisherPackage.monitorControl.name, format: .sparkle,
            endpoint: PublisherPackage.monitorControl.feed, website: "monitorcontrol.app",
            notes: "github.com/MonitorControl/MonitorControl/releases"),
        "fr.handbrake.HandBrake": .init(name: "HandBrake", format: .github,
            endpoint: "api.github.com/repos/HandBrake/HandBrake/releases/latest", website: "handbrake.fr",
            notes: "github.com/HandBrake/HandBrake/releases"),
        "com.obsproject.obs-studio": .init(name: "OBS", format: .github,
            endpoint: "api.github.com/repos/obsproject/obs-studio/releases/latest", website: "obsproject.com",
            notes: "github.com/obsproject/obs-studio/releases"),
        PublisherPackage.rectangle.bundleID: .init(name: PublisherPackage.rectangle.name, format: .sparkle,
            endpoint: PublisherPackage.rectangle.feed, website: "rectangleapp.com",
            notes: "github.com/rxhanson/Rectangle/releases"),
        PublisherPackage.iina.bundleID: .init(name: PublisherPackage.iina.name, format: .sparkle, endpoint: PublisherPackage.iina.feed,
            website: "iina.io", notes: "github.com/iina/iina/releases"),
        PublisherPackage.appCleaner.bundleID: .init(name: PublisherPackage.appCleaner.name, format: .sparkle,
            endpoint: PublisherPackage.appCleaner.feed, website: "freemacsoft.net/appcleaner/",
            notes: "freemacsoft.net/appcleaner/releasenotes.html"),
        PublisherPackage.iTerm.bundleID: .init(name: PublisherPackage.iTerm.name, format: .sparkle, endpoint: PublisherPackage.iTerm.feed,
            website: "iterm2.com", notes: "iterm2.com/downloads.html"),
        PublisherPackage.sloth.bundleID: .init(name: PublisherPackage.sloth.name, format: .sparkle,
            endpoint: PublisherPackage.sloth.feed, website: "sveinbjorn.org/sloth",
            notes: "github.com/sveinbjornt/Sloth/releases"),
        PublisherPackage.latest.bundleID: .init(name: PublisherPackage.latest.name, format: .sparkle,
            endpoint: PublisherPackage.latest.feed, website: "max.codes/latest/",
            notes: "github.com/mangerlahn/Latest/releases"),
        PublisherPackage.itsycal.bundleID: .init(name: PublisherPackage.itsycal.name, format: .sparkle,
            endpoint: PublisherPackage.itsycal.feed, website: "www.mowglii.com/itsycal/",
            notes: "itsycal.s3.amazonaws.com/releasenotes.html"),
        PublisherPackage.keyboardCleanTool.bundleID: .init(name: PublisherPackage.keyboardCleanTool.name, format: .sparkle,
            endpoint: PublisherPackage.keyboardCleanTool.feed, website: "folivora.ai/keyboardcleantool/", notes: nil),
        PublisherPackage.codexBar.bundleID: .init(name: PublisherPackage.codexBar.name, format: .sparkle,
            endpoint: PublisherPackage.codexBar.feed, website: "github.com/steipete/CodexBar",
            notes: "github.com/steipete/CodexBar/releases"),
        PublisherPackage.repoBar.bundleID: .init(name: PublisherPackage.repoBar.name, format: .sparkle,
            endpoint: PublisherPackage.repoBar.feed, website: "github.com/steipete/RepoBar",
            notes: "github.com/steipete/RepoBar/releases"),
        PublisherPackage.trimmy.bundleID: .init(name: PublisherPackage.trimmy.name, format: .sparkle,
            endpoint: PublisherPackage.trimmy.feed, website: "github.com/steipete/Trimmy",
            notes: "github.com/steipete/Trimmy/releases"),
        PublisherPackage.ice.bundleID: .init(name: PublisherPackage.ice.name, format: .sparkle,
            endpoint: PublisherPackage.ice.feed, website: "github.com/jordanbaird/Ice",
            notes: "github.com/jordanbaird/Ice/releases"),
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

    static let storeLimit = 96
    static var country: String {
        guard let region = Locale.current.region?.identifier, region.wholeMatch(of: /[A-Z]{2}/) != nil else { return "us" }
        return region.lowercased()
    }

    static func check(_ apps: [InstalledApp], store: Bool, publishers: Bool, duplicateIDs: Set<String>,
                      reviewInstallers: Bool, storeOffset: Int = 0, selectedStore: [URL: Stamp]? = nil,
                      fetch: @escaping @Sendable (URL) async throws -> Data) async throws
        -> (releases: [URL: Self], coverage: [VersionSource: UpdateSchedule.Coverage], lookups: [URL: StoreLookup]) {
        var storeIDs = [String: [URL]](), direct = [String: [URL]]()
        var receipts = [URL: Stamp]()
        for app in apps {
            try Task.checkCancellation()
            let id = app.bundleID
            let folder = app.url.appending(path: "Contents/_MASReceipt", directoryHint: .isDirectory)
            if let receipt = metadata(folder.appending(path: "receipt")) {
                guard store, id.utf8.count <= 255, directoryInfo(folder) != nil,
                      receipt.st_mode & S_IFMT == S_IFREG, receipt.st_size > 0,
                      selectedStore == nil || selectedStore?[app.url] == Stamp(receipt) else { continue }
                storeIDs[id, default: []].append(app.url)
                receipts[app.url] = Stamp(receipt)
            } else if publishers, let publisher = sources[id], publisher.name == app.name {
                direct[id, default: []].append(app.url)
            }
        }
        let ids = storeIDs.keys.sorted()
        let offset = ids.indices.contains(storeOffset) ? storeOffset : 0
        let page = Array(ids.dropFirst(offset).prefix(storeLimit))
        let region = country
        // Bound request count and query length even with an unusually large app inventory.
        return try await withThrowingTaskGroup(of: (VersionSource, [String: Self]?, [String]).self) { group in
            for start in stride(from: 0, to: page.count, by: 6) {
                let batch = Array(page[start..<min(start + 6, page.count)])
                guard let url = URL(string: "https://itunes.apple.com/lookup?bundleId=\(batch.joined(separator: ","))&entity=macSoftware&country=\(region)") else { continue }
                group.addTask {
                    try Task.checkCancellation()
                    guard let data = try? await fetch(url) else { return (.store, nil, batch) }
                    return (.store, parseListings(data, ids: batch, region: region), batch)
                }
            }
            for id in direct.keys {
                guard let publisher = sources[id], let url = URL(string: "https://" + publisher.endpoint) else { continue }
                group.addTask {
                    try Task.checkCancellation()
                    guard let data = try? await fetch(url), let release = publisherRelease(data, id: id) else { return (.publishers, nil, []) }
                    return (.publishers, [id: release], [])
                }
            }
            var result = [URL: Self]()
            var matched = [VersionSource: Int]()
            var failed = Set<VersionSource>()
            var checkedIDs = Set<String>()
            for try await (source, entries, batch) in group {
                try Task.checkCancellation()
                guard let entries else { failed.insert(source); continue }
                checkedIDs.formUnion(batch)
                for (id, release) in entries {
                    let paths = release.source == "App Store" ? storeIDs[id] : direct[id]
                    var checked = release
                    if let package = release.package, !release.requiresNewerSystem {
                        if !reviewInstallers {
                            checked.publisherBlock = "For in-app installation, enable publishers in Sources and run a fresh manual check."
                        } else if paths?.count == 1, !duplicateIDs.contains(id.lowercased()),
                           let app = apps.first(where: { $0.url == paths?.first }) {
                            let offer = PublisherUpdate.review(app: app, package: package)
                            checked.publisherUpgrade = offer.update
                            checked.publisherBlock = offer.block
                        } else {
                            checked.publisherBlock = "Multiple installations share this identifier. Check which copy you use."
                        }
                    }
                    for path in paths ?? [] {
                        checked.receipt = receipts[path]
                        result[path] = checked
                    }
                    matched[source, default: 0] += 1
                }
            }
            try Task.checkCancellation()
            var coverage = [VersionSource: UpdateSchedule.Coverage]()
            var lookups = [URL: StoreLookup]()
            if store {
                let attempted = Set(page)
                let date = Date()
                for (id, urls) in storeIDs {
                    for url in urls {
                        guard let receipt = receipts[url] else { continue }
                        let status: StoreLookup.Status = !attempted.contains(id) ? .waiting :
                            !checkedIDs.contains(id) ? .failed : result[url] == nil ? .unlisted : .verified
                        lookups[url] = StoreLookup(status: status, date: status == .waiting ? nil : date,
                                                   region: region, scheduled: !reviewInstallers, receipt: receipt)
                    }
                }
                coverage[.store] = .init(matched: matched[.store, default: 0], total: ids.count,
                                         limited: ids.count - page.count, failed: failed.contains(.store))
            }
            if publishers {
                coverage[.publishers] = .init(matched: matched[.publishers, default: 0], total: direct.count,
                                              limited: 0, failed: failed.contains(.publishers))
            }
            return (result, coverage, lookups)
        }
    }

    static func storeListings(_ data: Data, ids: [String], region: String) -> [String: Self] {
        parseListings(data, ids: ids, region: region) ?? [:]
    }

    private static func parseListings(_ data: Data, ids: [String], region: String) -> [String: Self]? {
        struct Response: Decodable {
            struct Item: Decodable {
                let bundleId, kind, version: String
                let trackId: UInt64
                let minimumOsVersion, releaseNotes: String?
            }
            let results: [Item]
        }
        guard data.count <= sizeLimit, region.wholeMatch(of: /[a-z]{2}/) != nil,
              let response = try? JSONDecoder().decode(Response.self, from: data) else { return nil }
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
        var package: PublisherPackage?
        switch publisher.format {
        case .sparkle:
            guard let latest = appcast(data, id: id) else { return nil }
            (version, minimum, package) = latest
        case .github:
            struct Release: Decodable {
                struct Asset: Decodable { let name: String }
                let draft, prerelease: Bool
                let tag_name, html_url: String
                let assets: [Asset]
            }
            guard let release = try? JSONDecoder().decode(Release.self, from: data),
                  !release.draft, !release.prerelease, release.assets.contains(where: { $0.name.hasSuffix(".dmg") }),
                  let notes = publisher.notes, release.html_url == "https://\(notes)/tag/\(release.tag_name)" else { return nil }
            version = release.tag_name.hasPrefix("v") ? String(release.tag_name.dropFirst()) : release.tag_name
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
        var release = Self(source: publisher.format == .sparkle ? "Sparkle" : "Publisher", version: version,
                    minimumSystem: minimum, destination: page, notes: nil, notesURL: publisher.notes.flatMap { URL(string: "https://" + $0) },
                    package: package)
        if package == nil {
            if PublisherPackage.diskImageSigners.contains(where: { $0.bundleID == id }) {
                release.publisherBlock = "Direct updates require signed disk images with one matching stable release. Check the app’s own updater."
            } else if ["org.m0k.transmission", "eu.exelban.Stats"].contains(id) {
                release.publisherBlock = "This publisher’s disk images aren’t verified for direct installation. Use the app’s own updater."
            } else if id == PublisherPackage.trimmy.bundleID {
                release.publisherBlock = "Direct Trimmy updates require Apple silicon and a verified arm64 ZIP. Check the app’s own updater."
            } else if PublisherPackage.supported.contains(where: { $0.bundleID == id }) {
                release.publisherBlock = "This release lacks an unambiguous signed ZIP from the expected source. Check the app’s own updater."
            }
        }
        return release
    }

    private static func appcast(_ data: Data, id: String) -> (String, String?, PublisherPackage?)? {
        guard let xml = String(data: data, encoding: .utf8), !xml.contains("\0"),
              !xml.contains("<!DOCTYPE"), !xml.contains("<!ENTITY"),
              let doc = try? XMLDocument(xmlString: xml, options: .nodeLoadExternalEntitiesNever),
              let root = doc.rootElement(), root.name == "rss",
              let channel = root.elements(forName: "channel").first else { return nil }
        let strict = PublisherPackage.diskImageSigners.contains { $0.bundleID == id }
            || id == PublisherPackage.repoBar.bundleID || id == PublisherPackage.trimmy.bundleID
        var newest: (version: AppVersion, display: String, minimum: String?, package: PublisherPackage?)?
        for item in channel.elements(forName: "item") {
            guard let enclosure = item.elements(forName: "enclosure").first else { continue }
            // Sparkle permits item elements or enclosure attributes. Ambiguous metadata is advisory only.
            let metadata = (item.children ?? []) + (enclosure.attributes ?? [])
            let fields = Dictionary(grouping: metadata, by: { $0.name ?? "" })
            func field(_ key: String) -> String? {
                fields["sparkle:" + key]?.first?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            guard field("channel") == nil, field("maximumSystemVersion") == nil, field("deltaFrom") == nil,
                  field("os").map({ $0 == "macos" }) != false,
                  let text = field("shortVersionString") ?? field("version"), text.contains("."),
                  let version = AppVersion(text), newest.map({ version >= $0.version }) ?? true else { continue }
            if newest?.version == version {
                newest?.package = nil
                continue
            }
            let minimum = field("minimumSystemVersion")
            guard minimum.map({ AppVersion($0) != nil }) != false else { continue }
            let package: PublisherPackage?
            if root.elements(forName: "channel").count == 1, item.elements(forName: "enclosure").count == 1,
               !strict || supportedPackageFields(metadata, id: id), let minimum, let build = field("version"),
               ["version", "shortVersionString", "minimumSystemVersion", "os"].allSatisfy({ (fields["sparkle:" + $0]?.count ?? 0) <= 1 }) {
                package = PublisherPackage(enclosure: enclosure, id: id, version: text, build: build, minimumSystem: minimum)
            } else {
                package = nil
            }
            newest = (version, text, minimum, package)
        }
        return newest.map { ($0.display, $0.minimum, $0.package) }
    }

    // Unknown Sparkle constraints leave the release advisory. Trimmy ships only an arm64 ZIP.
    private static func supportedPackageFields(_ metadata: [XMLNode], id: String) -> Bool {
        if id == PublisherPackage.trimmy.bundleID {
            #if arch(arm64)
            let hardware = metadata.filter { $0.name == "sparkle:hardwareRequirements" }
            guard hardware.count == 1, hardware.first?.stringValue == "arm64" else { return false }
            #else
            return false
            #endif
        }
        guard metadata.filter({ $0.name == "sparkle:edSignature" }).count == 1 else { return false }
        return metadata.allSatisfy { node in
            guard let name = node.name, name.contains(":") else { return true }
            guard node.uri == "http://www.andymatuschak.org/xml-namespaces/sparkle" else { return false }
            switch name {
            case "sparkle:hardwareRequirements": return id == PublisherPackage.trimmy.bundleID
            case "sparkle:version", "sparkle:shortVersionString", "sparkle:minimumSystemVersion",
                 "sparkle:edSignature", "sparkle:dsaSignature", "sparkle:releaseNotesLink",
                 "sparkle:deltas", "sparkle:os":
                return true
            default:
                return false
            }
        }
    }
}
