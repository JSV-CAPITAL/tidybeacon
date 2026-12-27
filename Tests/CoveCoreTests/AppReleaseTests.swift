import Foundation
import XCTest
@testable import CoveCore

final class AppReleaseTests: XCTestCase {
    private func install(_ parent: URL, _ name: String, id: String, store: Bool) throws {
        let fm = FileManager.default
        let contents = parent.appending(path: "\(name).app/Contents", directoryHint: .isDirectory)
        let binary = contents.appending(path: "MacOS/Example")
        try fm.createDirectory(at: binary.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("example".utf8).write(to: binary)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: binary.path)
        let plist = try PropertyListSerialization.data(fromPropertyList: [
            "CFBundlePackageType": "APPL", "CFBundleIdentifier": id, "CFBundleShortVersionString": "1.0",
            "CFBundleExecutable": "Example", "SUFeedURL": "https://untrusted.example/feed.xml"
        ], format: .binary, options: 0)
        try plist.write(to: contents.appending(path: "Info.plist"))
        if store {
            let receipt = contents.appending(path: "_MASReceipt/receipt")
            try fm.createDirectory(at: receipt.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("fixture".utf8).write(to: receipt)
        }
    }

    @MainActor func testOptionalChecksRequireConsentAndNeverContactInstalledFeedURLs() async throws {
        let home = try fixture()
        let apps = Applications(home: home, applications: home)
        try install(home, "Sample", id: "org.example.Sample", store: true)
        try install(home, "Ignore", id: "org.example.Hidden", store: true)
        try install(home, "Visual Studio Code", id: "com.microsoft.VSCode", store: false)
        try install(home, "Renamed", id: "org.mozilla.firefox", store: false)
        try install(home, "Unknown", id: "org.example.Other", store: false)
        var catalog = AppCatalog { throw URLError(.notConnectedToInternet) }
        catalog.fetchRelease = { _ in XCTFail("Unexpected additional request"); return Data() }
        let initial = try await UpdateCheck.run(apps: apps, catalog: catalog, brew: nil) { _, _ in }
        XCTAssertEqual(initial.rows.count, 5)
        XCTAssertTrue(initial.rows.allSatisfy { !$0.checked && $0.release == nil })
        catalog.fetchRelease = { url in
            XCTAssertEqual(url.scheme, "https")
            switch url.host {
            case "itunes.apple.com":
                let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
                XCTAssertEqual(query.first { $0.name == "bundleId" }?.value, "org.example.Sample")
                XCTAssertEqual(query.first { $0.name == "entity" }?.value, "macSoftware")
                return Data(#"""
                    {"results":[{"kind":"mac-software","bundleId":"org.example.Sample","trackId":1234,
                        "version":"3.0","minimumOsVersion":"999.0","releaseNotes":"Changes",
                        "trackViewUrl":"https://example.com/fake"}]}
                    """#.utf8)
            case "update.code.visualstudio.com":
                return Data(#"["2.0","1.1"]"#.utf8)
            default:
                XCTFail("Unexpected request"); return Data()
            }
        }
        let report = try await UpdateCheck.run(apps: apps, catalog: catalog, brew: nil, includeStore: true,
                                               includePublishers: true, excluding: ["org.example.hidden"]) { _, _ in }
        XCTAssertTrue(report.catalogFailed)
        XCTAssertEqual(report.rows.filter(\.checked).count, 2)
        XCTAssertEqual(report.rows.filter(\.available).map(\.app.name), ["Visual Studio Code"])
        let store = try XCTUnwrap(report.rows.first { $0.app.name == "Sample" })
        XCTAssertTrue(store.incompatible)
        XCTAssertFalse(store.available)
        XCTAssertNil(store.upgrade)
        XCTAssertEqual(store.release?.notes, "Changes")
        XCTAssertEqual(store.release?.destination.host, "apps.apple.com")
        XCTAssertTrue(store.release?.destination.path.hasSuffix("/app/id1234") == true)
    }

    func testStoreIgnoresIOSMismatchesAmbiguityAndBadVersions() {
        let row = #"{"kind":"mac-software","bundleId":"org.example.App","trackId":123,"version":"2.0"}"#
        func release(_ list: String) -> AppRelease? {
            AppRelease.storeListings(Data("{\"results\":[\(list)]}".utf8), ids: ["org.example.App"], region: "us").values.first
        }
        XCTAssertEqual(release(row)?.version, "2.0")
        XCTAssertNil(release(row + "," + row))
        for (before, after) in [("mac-software", "software"), ("org.example.App", "org.example.Other"),
                                ("123", "-1"), ("2.0", "beta")] {
            XCTAssertNil(release(row.replacingOccurrences(of: before, with: after)))
        }
    }

    func testSparkleUsesStableDisplayVersionsAndCuratedDestinationsOnly() throws {
        let first = """
        <item><sparkle:version>180</sparkle:version><sparkle:shortVersionString>2.11</sparkle:shortVersionString>
        <sparkle:minimumSystemVersion>14.0</sparkle:minimumSystemVersion>
        <sparkle:releaseNotesLink>https://untrusted.example/news</sparkle:releaseNotesLink>
        <enclosure url="https://untrusted.example/install" />
        <sparkle:deltas><enclosure sparkle:version="50.0"/></sparkle:deltas></item>
        """
        let beta = "<item><sparkle:channel>beta</sparkle:channel><enclosure sparkle:version=\"4.0\"/></item>"
        let old = "<item><enclosure sparkle:version=\"2.9\"/></item>"
        func parsed(_ items: String, prefix: String = "") -> AppRelease? {
            let xml = """
            \(prefix)<rss xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">
            <channel>\(items)</channel></rss>
            """
            return AppRelease.publisherRelease(Data(xml.utf8), id: "com.knollsoft.Rectangle")
        }
        let latest = try XCTUnwrap(parsed(beta + first + old))
        XCTAssertEqual(latest.source, "Sparkle")
        XCTAssertEqual(latest.version, "2.11")
        XCTAssertEqual(latest.minimumSystem, "14.0")
        XCTAssertEqual(latest.notesURL?.host, "github.com")
        XCTAssertEqual(latest.destination.host, "rectangleapp.com")
        XCTAssertEqual(parsed(old)?.version, "2.9")
        XCTAssertNil(parsed(beta))
        XCTAssertNil(parsed(first, prefix: "<!DOCTYPE rss [<!ENTITY fixture '2.0'>]>"))
        XCTAssertNil(parsed(first.replacingOccurrences(of: "14.0", with: "invalid")))
    }

    func testStablePublisherFormatsAndBounds() {
        func parse(_ json: String, _ id: String) -> AppRelease? {
            AppRelease.publisherRelease(Data(json.utf8), id: id)
        }
        XCTAssertEqual(parse(#"{"versions":[{"version":"114.0.0.1"}]}"#, "com.google.Chrome")?.version, "114.0.0.1")
        XCTAssertEqual(parse(#"{"LATEST_FIREFOX_VERSION":"115"}"#, "org.mozilla.firefox")?.version, "115")
        XCTAssertNil(parse(#"{"LATEST_FIREFOX_VERSION":"116b4"}"#, "org.mozilla.firefox"))
        XCTAssertNil(parse(#"["5.0"]"#, "untrusted.source"))
        XCTAssertNil(parse(#"["5.0"]"# + String(repeating: " ", count: AppRelease.sizeLimit), "com.microsoft.VSCode"))
    }
}
