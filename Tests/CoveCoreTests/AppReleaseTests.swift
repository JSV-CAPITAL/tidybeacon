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

    func testScheduledConsentAndRetryAreIndependentOfTheCatalog() throws {
        let now = Date(timeIntervalSince1970: 3_000_000)
        let day = now + 86_400
        var plan = UpdateSchedule(cadence: .daily, since: now)
        XCTAssertEqual(plan.due(at: day), [.catalog])
        plan.set(.store, enabled: true, cadence: .daily, at: now)
        plan.set(.publishers, enabled: true, cadence: .daily, at: now)
        let done = UpdateSchedule.Coverage(matched: 2, total: 4, limited: 0, failed: false)
        let partial = UpdateSchedule.Coverage(matched: 4, total: 6, limited: 0, failed: true)
        plan.record([.store: partial, .catalog: done, .publishers: done], at: day, cadence: .daily)
        plan = try JSONDecoder().decode(UpdateSchedule.self, from: JSONEncoder().encode(plan))
        XCTAssertTrue(plan.due(at: day + 3599).isEmpty)
        XCTAssertEqual(plan.due(at: day + 3600), [.store])
        XCTAssertEqual(plan.records[.store]?.coverage?.matched, 4)
        plan.record([.store: partial], at: day + 3600, cadence: .daily)
        XCTAssertTrue(plan.due(at: day + 7200).isEmpty)
        XCTAssertEqual(plan.due(at: day + 86_400), [.catalog, .publishers])
        plan.set(.publishers, enabled: false, cadence: .daily, at: day)
        XCTAssertEqual(plan.due(at: day + 86_400), [.catalog])
        plan.reschedule(.off, at: day)
        XCTAssertTrue(plan.records.isEmpty)
        plan.reschedule(.weekly, at: day)
        XCTAssertEqual(Set(plan.records.keys), [.catalog])
    }

    func testChangedPublisherConsentPausesOnlyPublisherRequestsUntilReviewed() throws {
        XCTAssertFalse(AppRelease.needsPublisherReview(["store", "brew"]))
        XCTAssertTrue(AppRelease.needsPublisherReview(["store", "publisher"]))
        XCTAssertTrue(AppRelease.needsPublisherReview(["publisher.legacy"]))
        XCTAssertFalse(AppRelease.needsPublisherReview([AppRelease.publisherScope]))
        let now = Date.now
        var plan = UpdateSchedule(cadence: .daily, since: now)
        plan.set(.store, enabled: true, cadence: .daily, at: now)
        plan.set(.publishers, enabled: true, cadence: .daily, at: now)
        let encoded = try JSONEncoder().encode(plan)
        var legacy = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        legacy.removeValue(forKey: "publisherScope")
        plan = try JSONDecoder().decode(UpdateSchedule.self, from: JSONSerialization.data(withJSONObject: legacy))
        XCTAssertTrue(plan.publisherApprovalPending)
        XCTAssertEqual(plan.due(at: now + 172_800), [.catalog, .store])
        XCTAssertNil(plan.records[.store]?.storeOffset)
        plan = try JSONDecoder().decode(UpdateSchedule.self, from: JSONEncoder().encode(plan))
        XCTAssertTrue(plan.publisherApprovalPending)
        plan.set(.publishers, enabled: true, cadence: .daily, at: now)
        plan = try JSONDecoder().decode(UpdateSchedule.self, from: JSONEncoder().encode(plan))
        XCTAssertFalse(plan.publisherApprovalPending)
        XCTAssertEqual(plan.due(at: now + 172_800), [.catalog, .store, .publishers])
    }

    @MainActor func testPartialScheduledRetryKeepsOtherResultsOnlyForUnchangedApps() async throws {
        let home = try fixture()
        let apps = Applications(home: home, applications: home)
        try install(home, "Sample", id: "org.example.Sample", store: true)
        try install(home, "Hidden", id: "org.example.Hidden", store: true)
        try install(home, "Visual Studio Code", id: "com.microsoft.VSCode", store: false)
        let hidden: Set<String> = ["org.example.hidden"]
        var mock = AppCatalog { Data("[{}]".utf8) }
        mock.fetchRelease = { url in
            if url.host == "itunes.apple.com" {
                XCTAssertFalse(url.absoluteString.contains("Hidden"))
                throw URLError(.notConnectedToInternet)
            }
            XCTAssertEqual(url.host, "update.code.visualstudio.com")
            return Data(#"["2.0"]"#.utf8)
        }
        let initial = try await UpdateCheck.scheduled(apps: apps, catalog: mock, due: Set(VersionSource.allCases),
                                                     previous: nil, excluding: hidden, ignoring: .init())
        XCTAssertTrue(initial.sources[.store]?.failed == true)
        XCTAssertEqual(initial.sources[.store]?.total, 1)
        XCTAssertEqual(initial.sources[.publishers]?.matched, 1)
        XCTAssertEqual(initial.rows.filter(\.available).map(\.app.name), ["Visual Studio Code"])
        var retry = AppCatalog { XCTFail("Unnecessary catalog request"); return Data() }
        retry.fetchRelease = { url in
            XCTAssertEqual(url.host, "itunes.apple.com")
            XCTAssertFalse(url.absoluteString.contains("Hidden"))
            return Data(#"{"results":[{"kind":"mac-software","bundleId":"org.example.Sample","trackId":1234,"version":"3.0"}]}"#.utf8)
        }
        let second = try await UpdateCheck.scheduled(apps: apps, catalog: retry, due: [.store],
                                                    previous: initial, excluding: hidden, ignoring: .init())
        XCTAssertEqual(Set(second.sources.keys), [.store])
        XCTAssertEqual(second.sources[.store]?.matched, 1)
        XCTAssertEqual(second.rows.filter(\.available).count, 2)
        XCTAssertEqual(second.rows.first { $0.app.name == "Visual Studio Code" }?.scheduledAt, initial.date)
        XCTAssertTrue(second.rows.allSatisfy { $0.installable == nil })
        try Data("changed".utf8).write(to: home.appending(path: "Visual Studio Code.app/Contents/MacOS/Example"))
        retry.fetchRelease = { _ in throw URLError(.timedOut) }
        let failed = try await UpdateCheck.scheduled(apps: apps, catalog: retry, due: [.store],
                                                    previous: second, excluding: hidden, ignoring: .init())
        XCTAssertTrue(failed.rows.allSatisfy { $0.release == nil })
        XCTAssertEqual(failed.sources[.store]?.failed, true)
    }

    @MainActor func testScheduledStoreRespectsLookupCapAndDoesNotRetryMissingListings() async throws {
        let home = try fixture()
        let apps = Applications(home: home, applications: home)
        for i in 0..<97 {
            try install(home, "Purchase \(i)", id: "org.example.Z\(String(format: "%03d", i))", store: true)
        }
        var mock = AppCatalog { XCTFail("Catalog not due"); return Data() }
        mock.fetchRelease = { url in
            XCTAssertEqual(url.host, "itunes.apple.com")
            XCTAssertFalse(url.absoluteString.contains("Z096"))
            return Data(#"{"results":[]}"#.utf8)
        }
        let report = try await UpdateCheck.scheduled(apps: apps, catalog: mock, due: [.store],
                                                    previous: nil, excluding: [], ignoring: .init())
        XCTAssertEqual(report.sources[.store]?.total, 97)
        XCTAssertEqual(report.sources[.store]?.limited, 1)
        XCTAssertEqual(report.sources[.store]?.matched, 0)
        XCTAssertEqual(report.sources[.store]?.failed, false)
        XCTAssertEqual(report.manualStoreCount(.waiting), 0)
        XCTAssertEqual(report.rows.filter { $0.storeLookup?.status == .unlisted }.count, 96)

        var plan = UpdateSchedule(cadence: .daily, since: .now)
        plan.set(.store, enabled: true, cadence: .daily, at: .now)
        plan.record(report.sources, at: .now, cadence: .daily)
        XCTAssertNil(plan.records[.store]?.storeOffset)
        plan.rotateStore(true)
        plan.record(report.sources, at: .now, cadence: .daily)
        let data = try JSONEncoder().encode(plan)
        XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("org.example"))
        plan = try JSONDecoder().decode(UpdateSchedule.self, from: data)
        XCTAssertEqual(plan.records[.store]?.storeOffset, 96)
        mock.fetchRelease = { url in
            XCTAssertEqual(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first?.value,
                           "org.example.Z096")
            return Data(#"{"results":[{"kind":"mac-software","bundleId":"org.example.Z096","trackId":1,"version":"2.0"}]}"#.utf8)
        }
        let end = try await UpdateCheck.scheduled(apps: apps, catalog: mock, due: [.store],
                                                  previous: report, excluding: [], ignoring: .init(),
                                                  storeOffset: plan.records[.store]?.storeOffset)
        XCTAssertEqual(end.rows.filter(\.available).map(\.app.bundleID), ["org.example.Z096"])
        XCTAssertEqual(end.rows.filter { $0.storeLookup?.status == .unlisted }.count, 96)
        XCTAssertEqual(end.sources[.store]?.matched, 1)
        XCTAssertEqual(end.sources[.store]?.limited, 96)
        let failure = UpdateSchedule.Coverage(matched: 0, total: 97, limited: 96, failed: true)
        plan.record([.store: failure], at: .now, cadence: .daily)
        XCTAssertEqual(plan.records[.store]?.storeOffset, 96)
        plan.record(end.sources, at: .now, cadence: .daily)
        XCTAssertEqual(plan.records[.store]?.storeOffset, 0)
        plan.rotateStore(false)
        XCTAssertNil(plan.records[.store]?.storeOffset)
        plan.rotateStore(true)
        plan.reschedule(.off, at: .now)
        plan.reschedule(.weekly, at: .now)
        XCTAssertNil(plan.records[.store])
    }

    @MainActor func testManualStorePagesRespectChangedInventoryConsentAndFailures() async throws {
        let home = try fixture()
        let apps = Applications(home: home, applications: home)
        for i in 0...100 {
            try install(home, "Purchase \(i)", id: "org.example.Z\(String(format: "%03d", i))", store: true)
        }
        var mock = AppCatalog { Data("[{}]".utf8) }
        mock.fetchRelease = { url in
            XCTAssertEqual(url.host, "itunes.apple.com")
            if url.absoluteString.contains("Z006") { throw URLError(.timedOut) }
            return Data(#"{"results":[{"kind":"mac-software","bundleId":"org.example.Z000","trackId":1,"version":"2.0"}]}"#.utf8)
        }
        let first = try await UpdateCheck.run(apps: apps, catalog: mock, brew: nil, includeStore: true) { _, _ in }
        XCTAssertEqual(first.manualStoreCount(.waiting), 5)
        XCTAssertEqual(first.manualStoreCount(.failed), 6)
        XCTAssertEqual(first.manualStoreCount(.unlisted), 89)
        let match = try XCTUnwrap(first.rows.first(where: \.available))
        let saved = try XCTUnwrap(match.storeLookup?.date)
        let later = Date.now + 3600
        let reminder = try XCTUnwrap(UpdateDeferral(row: match, remindAt: later))
        let hidden: Set<String> = ["org.example.z098"]
        try Data("new".utf8).write(to: home.appending(path: "Purchase 96.app/Contents/_MASReceipt/receipt"), options: .atomic)
        try Data("new".utf8).write(to: home.appending(path: "Purchase 97.app/Contents/MacOS/Example"))
        try FileManager.default.removeItem(at: home.appending(path: "Purchase 99.app"))
        try install(home, "New", id: "org.example.A", store: true)
        var next = AppCatalog { XCTFail("Store continuation must not contact the catalog"); return Data() }
        next.fetchRelease = { url in
            XCTAssertEqual(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first?.value,
                           "org.example.Z100")
            return Data(#"{"results":[]}"#.utf8)
        }
        do {
            _ = try await first.continueStore(apps: apps, catalog: next, enabled: false,
                                              retry: false, excluding: hidden, ignoring: .init()) { _, _ in }
            XCTFail("Continued a lookup after consent was revoked")
        } catch CocoaError.fileReadNoPermission {}
        let last = try await first.continueStore(apps: apps, catalog: next, enabled: true,
                                                 retry: false, excluding: hidden, ignoring: .init()) { _, _ in }
        XCTAssertEqual(last.sources[.store]?.total, 1)
        XCTAssertFalse(last.sources[.store]?.failed ?? true)
        XCTAssertEqual(last.manualStoreCount(.waiting), 0)
        XCTAssertEqual(last.manualStoreCount(.failed), 6)
        XCTAssertEqual(last.manualStoreCount(.unlisted), 90)
        XCTAssertEqual(last.rows.first(where: \.available)?.storeLookup?.date, saved)
        let deferrals = [match.app.bundleID.lowercased(): reminder]
        XCTAssertTrue(last.visible(ignoring: hidden, deferred: deferrals).rows.filter(\.available).isEmpty)
        XCTAssertEqual(last.visible(ignoring: hidden, deferred: deferrals, now: later).rows.filter(\.available).count, 1)
        next.fetchRelease = { url in
            XCTAssertEqual(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first?.value,
                           (6...11).map { "org.example.Z\(String(format: "%03d", $0))" }.joined(separator: ","))
            return Data(#"{"results":[]}"#.utf8)
        }
        let retried = try await last.continueStore(apps: apps, catalog: next, enabled: true,
                                                    retry: true, excluding: hidden, ignoring: .init()) { _, _ in }
        XCTAssertEqual(retried.manualStoreCount(.failed), 0)
        XCTAssertEqual(retried.manualStoreCount(.unlisted), 96)
        XCTAssertEqual(retried.rows.filter(\.checked).count, 1)
        XCTAssertTrue(retried.rows.allSatisfy { $0.installable == nil })
    }

    @MainActor func testScheduledCatalogOnlyAndReceiptChangeDuringStoreRequest() async throws {
        let home = try fixture()
        let apps = Applications(home: home, applications: home)
        try install(home, "Sample", id: "org.example.Sample", store: true)
        try install(home, "Visual Studio Code", id: "com.microsoft.VSCode", store: false)
        var mock = AppCatalog { Data("[{}]".utf8) }
        mock.fetchRelease = { _ in XCTFail("No opt-in for identifying requests"); return Data() }
        let initial = try await UpdateCheck.scheduled(apps: apps, catalog: mock, due: [.catalog],
                                                     previous: nil, excluding: [], ignoring: .init())
        XCTAssertEqual(Set(initial.sources.keys), [.catalog])
        XCTAssertEqual(initial.sources[.catalog]?.total, 1)
        let receipt = home.appending(path: "Sample.app/Contents/_MASReceipt/receipt")
        mock.fetchRelease = { url in
            XCTAssertEqual(url.host, "itunes.apple.com")
            try Data("changed".utf8).write(to: receipt, options: .atomic)
            return Data(#"{"results":[{"kind":"mac-software","bundleId":"org.example.Sample","trackId":1234,"version":"3.0"}]}"#.utf8)
        }
        let changed = try await UpdateCheck.scheduled(apps: apps, catalog: mock, due: [.store],
                                                     previous: initial, excluding: [], ignoring: .init())
        XCTAssertTrue(changed.rows.allSatisfy { !$0.available })
        XCTAssertEqual(changed.inventory.issues.count, 1)
        XCTAssertEqual(changed.sources[.store]?.matched, 0)
    }

    @MainActor func testCancelledScheduledLookupDiscardsLateReply() async throws {
        let home = try fixture()
        let apps = Applications(home: home, applications: home)
        try install(home, "Visual Studio Code", id: "com.microsoft.VSCode", store: false)
        let opened = AsyncStream<Void>.makeStream()
        let reply = AsyncStream<Void>.makeStream()
        var mock = AppCatalog { XCTFail("Catalog not due"); return Data() }
        mock.fetchRelease = { _ in
            opened.continuation.yield()
            for await _ in reply.stream { break }
            return Data(#"["2.0"]"#.utf8)
        }
        let lookup = Task { [mock] in
            defer { opened.continuation.finish() }
            return try await UpdateCheck.scheduled(apps: apps, catalog: mock, due: [.publishers],
                                                   previous: nil, excluding: [], ignoring: .init())
        }
        for await _ in opened.stream { break }
        lookup.cancel()
        reply.continuation.finish()
        do {
            _ = try await lookup.value
            XCTFail("Revoked request delivered a result")
        } catch is CancellationError {}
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

    @MainActor func testVendorInventoryUsesLocalCatalogOnlyAndNeverPromotesInstallers() async throws {
        let home = try fixture()
        let root = home.appending(path: "Tools", directoryHint: .isDirectory)
        let folder = root.appending(path: "Vendor", directoryHint: .isDirectory)
        let apps = Applications(home: home, applications: root)
        try install(folder, "Visual Studio Code", id: "com.microsoft.VSCode", store: false)
        try install(folder, "Purchase", id: "org.example.Purchase", store: true)
        try install(folder.appending(path: "Deeper"), "Embedded", id: "org.example.Deep", store: true)
        try install(root, "Omitted", id: "org.example.Ignored", store: true)
        let omitted = root.appending(path: "Omitted.app", directoryHint: .isDirectory)
        let rules = IgnoreList(paths: [omitted.path])
        var catalog = AppCatalog {
            Data(#"""
            [{"token":"visual-studio-code","tap":"homebrew/cask","disabled":false,"deprecated":false,"version":"2",
              "artifacts":[{"app":["Visual Studio Code.app"]},{"uninstall":[{"quit":"com.microsoft.VSCode"}]}]}]
            """#.utf8)
        }
        catalog.fetchRelease = { _ in XCTFail("Read-only or excluded installation leaked to a lookup"); return Data() }
        let report = try await UpdateCheck.run(apps: apps, catalog: catalog, brew: nil, includeStore: true,
                                               includePublishers: true, ignoring: rules) { _, _ in }
        XCTAssertEqual(report.rows.map(\.app.name), ["Purchase", "Visual Studio Code"])
        XCTAssertEqual(report.inventory.readOnly.count, 2)
        XCTAssertEqual(report.inventory.excluded.map(\.url), [omitted])
        XCTAssertTrue(report.rows.allSatisfy { $0.installable == nil && $0.release == nil && $0.app.blocked != nil })
        let editor = try XCTUnwrap(report.rows.first(where: \.available))
        XCTAssertEqual(editor.coverage, .manual)
        XCTAssertFalse(apps.matchesForUpdate(editor.app))
        XCTAssertEqual(report.excluding(["com.microsoft.vscode"]).inventory.readOnly.count, 2)
        let watched = await report.rechecking([editor.id], using: apps)
        XCTAssertEqual(watched.verified[editor.id], "1.0")
        XCTAssertTrue(watched.invalidated.isEmpty)
        XCTAssertNotNil(watched.report.rows.first(where: \.available)?.app.blocked)
    }

    @MainActor func testReadOnlyCopyWithSameIdentifierPreventsPublisherUpgrade() async throws {
        let home = try fixture()
        let apps = Applications(home: home, applications: home)
        let id = PublisherPackage.iTerm.bundleID
        try install(home, "iTerm", id: id, store: false)
        try install(home.appending(path: "Vendor"), "Archive", id: id, store: false)
        var catalog = AppCatalog { Data("[{}]".utf8) }
        catalog.fetchRelease = { _ in
            let signature = Data(repeating: 1, count: 64).base64EncodedString()
            return Data("""
            <rss xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle"><channel>
            <item><sparkle:minimumSystemVersion>13</sparkle:minimumSystemVersion>
            <enclosure url="https://iterm2.com/downloads/stable/iTerm2-3_7_11.zip" length="12"
            sparkle:version="3.7.11" sparkle:edSignature="\(signature)"/></item></channel></rss>
            """.utf8)
        }
        let report = try await UpdateCheck.run(apps: apps, catalog: catalog, brew: nil,
                                               includePublishers: true) { _, _ in }
        let row = try XCTUnwrap(report.rows.first { $0.app.name == "iTerm" })
        XCTAssertTrue(row.available)
        XCTAssertTrue(row.release?.publisherBlock?.contains("Multiple installations") == true)
        XCTAssertNil(row.publisherUpgrade)
        XCTAssertNil(row.installable)
        XCTAssertEqual(row.coverage, .manual)
    }

    @MainActor func testCheckDiscardsExecutableReplacedWhileCatalogIsLoading() async throws {
        let home = try fixture()
        let apps = Applications(home: home, applications: home)
        try install(home, "Visual Studio Code", id: "com.microsoft.VSCode", store: false)
        let app = try XCTUnwrap(apps.scan().apps.first)
        let binary = app.url.appending(path: "Contents/MacOS/Example")
        var catalog = AppCatalog {
            try Data("replaced".utf8).write(to: binary, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: binary.path)
            return Data("[{}]".utf8)
        }
        catalog.fetchRelease = { _ in XCTFail("Never query an outdated identity"); return Data() }
        let report = try await UpdateCheck.run(apps: apps, catalog: catalog, brew: nil,
                                               includePublishers: true) { _, _ in }
        XCTAssertTrue(report.rows.isEmpty)
        XCTAssertEqual(report.inventory.issues.map(\.url), [app.url])
        XCTAssertFalse(report.warnings.isEmpty)
        XCTAssertFalse(apps.matchesForUpdate(app))
    }

    func testDeferringOneReleaseDoesNotHideTheNextOrAnotherApp() throws {
        let home = try fixture()
        let apps = Applications(home: home, applications: home)
        try install(home, "Example", id: "org.Example.Editor", store: false)
        let app = try XCTUnwrap(apps.scan().apps.first)
        let now = Date()
        func report(_ version: String) -> UpdateCheck {
            let match = CatalogMatch(app: app, status: .newer, latest: version, token: "example")
            return UpdateCheck(rows: [UpdateRow(app: app, catalog: match, upgrade: nil, release: nil)],
                               warnings: [], date: now, catalogFailed: false)
        }
        let row = try XCTUnwrap(report("2.0").rows.first)
        let skipped = try XCTUnwrap(UpdateDeferral(row: row))
        let snoozed = try XCTUnwrap(UpdateDeferral(row: row, remindAt: now + 60))
        let saved = try JSONEncoder().encode(["org.example.editor": snoozed])
        let deferred = try JSONDecoder().decode([String: UpdateDeferral].self, from: saved)
        XCTAssertTrue(report("2.0.0").visible(ignoring: [], deferred: deferred, now: now).rows.isEmpty)
        XCTAssertEqual(report("2").visible(ignoring: [], deferred: deferred, now: now + 60).rows.count, 1)
        XCTAssertTrue(skipped.hides(row, now: now + 3600))
        XCTAssertFalse(report("2.1").visible(ignoring: [], deferred: deferred, now: now).rows.isEmpty)
        XCTAssertFalse(report("2").visible(ignoring: [], deferred: ["org.other": skipped]).rows.isEmpty)
        XCTAssertNil(UpdateDeferral(row: try XCTUnwrap(report("unknown").rows.first)))
    }

    @MainActor func testHandoffDetectsOnlyAnUpdatedCopyAtTheOriginalPath() async throws {
        let home = try fixture()
        let apps = Applications(home: home, applications: home)
        try install(home, "Example", id: "org.example.app", store: false)
        let app = try XCTUnwrap(apps.scan().apps.first)
        let match = CatalogMatch(app: app, status: .newer, latest: "3.0", token: "editor")
        let row = UpdateRow(app: app, catalog: match, upgrade: nil, release: nil)
        let report = UpdateCheck(rows: [row], warnings: [], date: Date(), catalogFailed: false)
        let url = app.url.appending(path: "Contents/Info.plist")
        var plist = try PropertyListDecoder().decode([String: String].self, from: Data(contentsOf: url))
        for (version, id, changed, available) in [("2.0", "org.other", false, true),
                                                  ("1.0", app.bundleID, false, true),
                                                  ("2.0", app.bundleID, true, true),
                                                  ("3.0", app.bundleID, true, false)] {
            plist["CFBundleShortVersionString"] = version
            plist["CFBundleIdentifier"] = id
            try PropertyListEncoder().encode(plist).write(to: url, options: .atomic)
            let next = await report.rechecking([row.id], using: apps)
            XCTAssertEqual(next.verified[row.id], id == app.bundleID ? version : nil)
            XCTAssertEqual(!next.changed.isEmpty, changed)
            if changed {
                XCTAssertEqual(next.report.rows.first?.available, available)
                XCTAssertTrue(next.invalidated.isEmpty)
            } else {
                // A different identifier or even a same-version plist replacement voids the old offer.
                XCTAssertTrue(next.report.rows.isEmpty)
                XCTAssertEqual(next.invalidated, [app.url])
                XCTAssertEqual(next.report.inventory.issues.map(\.url), [app.url])
            }
            XCTAssertEqual(next.report.date, report.date)
            XCTAssertNil(next.report.rows.first?.installable)
            let unwatched = await report.rechecking([], using: apps)
            XCTAssertTrue(unwatched.verified.isEmpty)
            XCTAssertTrue(unwatched.changed.isEmpty)
        }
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
        XCTAssertNil(latest.package)
        XCTAssertTrue(latest.publisherBlock?.contains("disk images") == true)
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

    func testGitHubRequiresExpectedRepositoryStableReleaseAndMacAsset() {
        let json = #"{"tag_name":"v3.1.6","draft":false,"prerelease":false,"html_url":"https://github.com/exelban/stats/releases/tag/v3.1.6","assets":[{"name":"Stats.dmg"}]}"#
        func parse(_ text: String) -> AppRelease? {
            AppRelease.publisherRelease(Data(text.utf8), id: "eu.exelban.Stats")
        }
        XCTAssertEqual(parse(json)?.version, "3.1.6")
        XCTAssertEqual(parse(json)?.destination.absoluteString, "https://github.com/exelban/stats")
        XCTAssertNil(parse(json)?.package)
        for (from, to) in [("exelban", "someone"), ("false", "true"), (".dmg", ".exe"), ("v3.1.6", "3.1.6-rc1")] {
            XCTAssertNil(parse(json.replacingOccurrences(of: from, with: to)))
        }
    }

    func testOnlyExactStableITermPackageCanBeConsidered() throws {
        let encoded = Data(repeating: 1, count: 64).base64EncodedString()
        let item = """
        <item><sparkle:minimumSystemVersion>13</sparkle:minimumSystemVersion>
        <enclosure url="https://iterm2.com/downloads/stable/iTerm2-3_7_11.zip" length="12"
        sparkle:version="3.7.11" sparkle:edSignature="\(encoded)"/></item>
        """
        func parse(_ content: String, id: String = PublisherPackage.iTerm.bundleID) -> AppRelease? {
            let xml = """
            <rss xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">
            <channel>\(content)</channel></rss>
            """
            return AppRelease.publisherRelease(Data(xml.utf8), id: id)
        }
        let entry = try XCTUnwrap(parse(item))
        XCTAssertEqual(entry.version, "3.7.11")
        let archive = try XCTUnwrap(entry.package)
        XCTAssertEqual(archive.bytes, 12)
        XCTAssertFalse(archive.authentic(Data(repeating: 1, count: 12)))
        XCTAssertFalse(archive.authentic(Data(repeating: 1, count: 13)))
        XCTAssertNil(entry.publisherUpgrade)
        XCTAssertNil(parse(item + item)?.package)
        for id in ["ch.sudo.cyberduck", "org.videolan.vlc", "org.m0k.transmission"] {
            XCTAssertEqual(parse(item, id: id)?.version, "3.7.11")
            XCTAssertNil(parse(item, id: id)?.package)
        }
        for (from, to) in [("iterm2.com", "iterm2.com.example"), ("https:", "http:"), ("3_7_11", "3_7_12"),
                           ("stable", "beta"), (encoded, "invalid"), ("12", "200000000"), (".zip", ".zip?q=1")] {
            XCTAssertNil(parse(item.replacingOccurrences(of: from, with: to))?.package)
        }
        let home = try fixture()
        try install(home, "iTerm", id: PublisherPackage.iTerm.bundleID, store: false)
        let app = try XCTUnwrap(Applications().inspect(home.appending(path: "iTerm.app")))
        XCTAssertNil(PublisherUpdate(app: app, package: archive))
    }

    func testAppCleanerMatchesOnlySignedStableZIPAndCompatibleBuild() throws {
        let signature = Data(repeating: 2, count: 64).base64EncodedString()
        let item = """
        <item><sparkle:minimumSystemVersion>15.6</sparkle:minimumSystemVersion>
        <enclosure url="https://github.com/freemacsoft/appcleaner/releases/download/3.7/AppCleaner_3.7.zip"
        sparkle:shortVersionString="3.7.0" sparkle:version="4485" length="4148798"
        sparkle:edSignature="\(signature)"/></item>
        """
        func parse(_ body: String, id: String = "net.freemacsoft.AppCleaner") -> AppRelease? {
            let xml = """
            <rss xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">
            <channel>\(body)</channel></rss>
            """
            return AppRelease.publisherRelease(Data(xml.utf8), id: id)
        }
        let release = try XCTUnwrap(parse(item))
        let package = try XCTUnwrap(release.package)
        XCTAssertEqual(package.signer, PublisherPackage.appCleaner)
        XCTAssertEqual(package.url.absoluteString, "https://freemacsoft.net/downloads/AppCleaner_3.7.zip")
        XCTAssertEqual(package.minimumSystem, "15.6")
        XCTAssertEqual(package.bytes, 4_148_798)
        XCTAssertFalse(package.authentic(Data(repeating: 0, count: Int(package.bytes))))
        XCTAssertNil(parse(item, id: PublisherPackage.iTerm.bundleID)?.package)
        XCTAssertNil(parse(item + item)?.package)
        for (from, to) in [("github.com", "github.com.example"), ("https:", "http:"), ("3.7.zip", "3.8.zip"),
                           ("download/3.7/", "download/beta/"), ("4485", "not-a-build"), ("15.6", "unknown"),
                           (signature, "bad"), ("4148798", "999999999"), (".zip", ".zip?evil")] {
            XCTAssertNil(parse(item.replacingOccurrences(of: from, with: to))?.package)
        }
        var plist: [String: Any] = ["CFBundleShortVersionString": "3.7", "CFBundleVersion": "4485", "LSMinimumSystemVersion": "13"]
        XCTAssertTrue(package.matchesReplacement(plist))
        for (field, value) in [("CFBundleShortVersionString", "3.6.8"), ("CFBundleVersion", "4486"),
                               ("LSMinimumSystemVersion", "999"), ("LSMinimumSystemVersion", "invalid")] {
            XCTAssertFalse(package.matchesReplacement(plist.merging([field: value]) { _, new in new }))
        }
        plist["LSMinimumSystemVersionByArchitecture"] = ["arm64": "999", "x86_64": "999"]
        XCTAssertFalse(package.matchesReplacement(plist))
        let home = try fixture()
        try install(home, "AppCleaner", id: package.signer.bundleID, store: false)
        let app = try XCTUnwrap(Applications().inspect(home.appending(path: "AppCleaner.app")))
        XCTAssertNil(PublisherUpdate(app: app, package: package))
    }

    func testPinnedUtilityUpdatesRequireAnUnambiguousStableFullArchive() throws {
        let samples: [(PublisherPackage.Signer, String, String, String, String, Bool)] = [
            (PublisherPackage.sloth, "3.6", "392", "11.5", "https://sveinbjorn.org/files/software/sloth/sloth-3.6.zip", false),
            (PublisherPackage.latest, "0.11", "1306", "10.15", "https://max.codes/latest/0.11.zip", true),
            (PublisherPackage.itsycal, "0.29.0", "7008", "27.0", "https://d1w6hgnrqxn8i.cloudfront.net/Itsycal-0.29.0.zip", false),
            (PublisherPackage.keyboardCleanTool, "9.0", "13", "13.0", "https://folivora.ai/releases/KeyboardCleanTool9.zip", true),
            (PublisherPackage.keyboardCleanTool, "8.3", "12", "13.0", "https://folivora.ai/releases/KeyboardCleanTool-8.3.zip", true),
            (PublisherPackage.codexBar, "0.88.3", "184", "14.0",
             "https://github.com/steipete/CodexBar/releases/download/v0.88.3/CodexBar-macos-universal-0.88.3.zip", true),
            (PublisherPackage.ice, "0.11.12", "1117", "14.0",
             "https://github.com/jordanbaird/ice-releases/releases/download/0.11.12/Ice.zip", true)
        ]
        let signature = Data(repeating: 1, count: 64).base64EncodedString()
        for (signer, version, build, minimum, address, elements) in samples {
            let itemVersions = """
            <sparkle:version>\(build)</sparkle:version>
            <sparkle:shortVersionString>\(version)</sparkle:shortVersionString>
            """
            let attributes = "sparkle:version=\"\(build)\" sparkle:shortVersionString=\"\(version)\""
            let xml = """
            <rss xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle"><channel><item>
            \(elements ? itemVersions : "")
            <sparkle:minimumSystemVersion>\(minimum)</sparkle:minimumSystemVersion>
            <enclosure url="\(address)" \(elements ? "" : attributes) length="12" sparkle:edSignature="\(signature)"/>
            <sparkle:deltas><enclosure url="https://example.org/delta" sparkle:deltaFrom="1"/></sparkle:deltas>
            </item></channel></rss>
            """
            func parse(_ text: String) -> PublisherPackage? {
                AppRelease.publisherRelease(Data(text.utf8), id: signer.bundleID)?.package
            }
            let package = try XCTUnwrap(parse(xml), signer.name)
            XCTAssertEqual(package.signer, signer)
            XCTAssertEqual(package.url.absoluteString, address)
            XCTAssertEqual(package.build, build)
            XCTAssertEqual(package.version, version)
            XCTAssertEqual(package.minimumSystem, minimum)
            let host = "release-assets.githubusercontent.com"
            let repository = signer == PublisherPackage.codexBar ? "1097695258" : "744101650"
            let asset = "https://\(host)/github-production-release-asset/\(repository)/540735b0-05c6-4fd0-96cb-349f5e2ab98e?proof=value"
            if signer == PublisherPackage.codexBar || signer == PublisherPackage.ice {
                XCTAssertEqual(package.assetURL(asset)?.absoluteString, asset)
                for (from, to) in [(host, "untrusted.example"), (host, "user@\(host)"), (host, "\(host):443"),
                                   ("https:", "http:"), (repository, "999"), (repository, "\(repository)/.."),
                                   (repository, "\(repository)%2F"), ("?proof", "#proof"), ("?proof=value", "")] {
                    XCTAssertNil(package.assetURL(asset.replacingOccurrences(of: from, with: to)))
                }
            } else {
                XCTAssertNil(package.assetURL(asset))
            }
            XCTAssertFalse(package.authentic(Data(repeating: 1, count: 12)))
            XCTAssertNil(AppRelease.publisherRelease(Data(xml.utf8), id: PublisherPackage.iTerm.bundleID)?.package)
            for (from, to) in [("https://", "https://example.org/"), (".zip", ".zip?mirror"),
                               (address, "https://example.org/\(version).zip"), (signature, "bad"),
                               ("<item>", "<item><sparkle:version>666</sparkle:version>"),
                               ("<item>", "<item><sparkle:channel>beta</sparkle:channel>"),
                               ("<item>", "<item><sparkle:minimumSystemVersion>10</sparkle:minimumSystemVersion>"),
                               (elements ? itemVersions : attributes, "")] {
                XCTAssertNil(parse(xml.replacingOccurrences(of: from, with: to)), signer.name)
            }
        }
    }

    func testPublisherHelperTimeoutStopsBeforeInstallation() throws {
        try PublisherUpdate.run("/usr/bin/true", [])
        XCTAssertThrowsError(try PublisherUpdate.run("/bin/sleep", ["5"], timeout: .milliseconds(25))) {
            XCTAssertTrue($0.localizedDescription.contains("timed out"))
        }
    }

    func testPublisherSwapPreservesOldBundleAndRollsBackFailedVerification() throws {
        let home = try fixture()
        let stage = home.appending(path: "stage", directoryHint: .isDirectory)
        for root in [home, stage] {
            try install(root, "Example", id: "org.example.Fixture", store: false)
        }
        func inspect(_ root: URL) throws -> InstalledApp {
            try XCTUnwrap(Applications().inspect(root.appending(path: "Example.app")))
        }
        let old = try inspect(home), new = try inspect(stage)
        var verified = false
        XCTAssertThrowsError(try PublisherUpdate.swap(old, new) { installed in
            verified = true
            XCTAssertEqual(installed.plistStamp, new.plistStamp)
            return false
        })
        XCTAssertTrue(verified)
        XCTAssertEqual(try inspect(home).plistStamp, old.plistStamp)
        XCTAssertEqual(try inspect(stage).plistStamp, new.plistStamp)
        try PublisherUpdate.swap(inspect(home), inspect(stage)) { $0.plistStamp == new.plistStamp }
        XCTAssertEqual(try inspect(home).plistStamp, new.plistStamp)
        XCTAssertEqual(try inspect(stage).plistStamp, old.plistStamp)
        XCTAssertThrowsError(try PublisherUpdate.swap(old, new) { _ in XCTFail("Stale selection"); return true })
    }
}
