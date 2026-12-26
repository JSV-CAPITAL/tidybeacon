import Foundation
import XCTest
@testable import CoveCore

final class CareScanTests: XCTestCase {
    private func prepare() throws -> URL {
        let home = try fixture()
        let fm = FileManager.default
        for path in ["Apps/Example.app/Contents/MacOS", "Library/LaunchAgents", "Library/Logs", "Downloads",
                     "Library/Caches/Google/Chrome/Default/Cache/Cache_Data"] {
            try fm.createDirectory(at: home.appending(path: path), withIntermediateDirectories: true)
        }
        let info = ["CFBundlePackageType": "APPL", "CFBundleIdentifier": "org.example.App",
                    "CFBundleShortVersionString": "1", "CFBundleExecutable": "Example",
                    "SUFeedURL": "https://example.invalid/feed"]
        let app = home.appending(path: "Apps/Example.app/Contents")
        try PropertyListEncoder().encode(info).write(to: app.appending(path: "Info.plist"))
        let binary = app.appending(path: "MacOS/Example")
        try Data("fixture".utf8).write(to: binary)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: binary.path)
        for label in ["org.example.good", "org.example.missing"] {
            let helper = ["Label": label, "Program": label.hasSuffix(".good") ? binary.path : home.appending(path: "missing").path]
            try PropertyListEncoder().encode(helper).write(to: home.appending(path: "Library/LaunchAgents/\(label).plist"))
        }
        for name in ["Downloads/A", "Downloads/B", "Library/Caches/Google/Chrome/Default/Cache/Cache_Data/item"] {
            try Data(repeating: 123, count: 4096).write(to: home.appending(path: name))
        }
        return home
    }

    private static func scan(_ home: URL, options: CareOptions = .init(),
                             catalog: AppCatalog = AppCatalog { XCTFail("Unexpected catalog access"); return Data() },
                             running: Set<String> = [], ignoring: IgnoreList = .init(),
                             progress: @Sendable (String, Int) -> Void = { _, _ in }) async throws -> CareReport {
        var scanner = CoveCore.Scanner(home: home)
        scanner.ignored = ignoring
        let apps = home.appending(path: "Apps", directoryHint: .isDirectory)
        let startup = StartupItems(home: home, library: home.appending(path: "Shared")) { arguments in
            XCTAssertEqual(arguments.first, "print-disabled")
            return "disabled services = {\n}"
        }
        return try await scanner.careScan(options: options, applications: Applications(home: home, applications: apps),
            browsers: BrowserStorage(home: home), mail: MailDownloads(home: home),
            integrity: AppIntegrity { app in
                XCTAssertTrue(options.includeIntegrity)
                return IntegrityRow(app: app, status: .adHoc)
            }, startup: startup, leftovers: Leftovers(home: home, applications: apps), catalog: catalog, isRunning: { id in
                if id == "com.apple.mail" { XCTAssertTrue(options.includeMail) }
                return running.contains(id)
            }, isKnown: { _ in false }, visibleApps: { [:] }, progress: progress)
    }

    func testOfflineChecksAndReviewFlags() async throws {
        let home = try prepare()
        let care = try await Self.scan(home)
        XCTAssertEqual(care.checks.map(\.id), CareTool.allCases)
        XCTAssertEqual(Set(care.checks.map(\.category)), Set(CareCategory.allCases))
        let checks = Dictionary(uniqueKeysWithValues: care.checks.map { ($0.id, $0) })
        XCTAssertNil(care.updates)
        XCTAssertNil(care.mail)
        XCTAssertEqual(checks[.updates]?.status, .off)
        XCTAssertEqual(checks[.mail]?.status, .off)
        XCTAssertEqual(checks[.browser]?.count, 1)
        XCTAssertEqual(checks[.integrity]?.count, 1)
        XCTAssertEqual(care.startupFlags.map(\.label), ["org.example.missing"])
        XCTAssertEqual(checks[.agents]?.count, 1)
        XCTAssertEqual(checks[.duplicates]?.count, 1)
        XCTAssertEqual(checks[.duplicates]?.bytes, care.smart.suggestedBytes)
        XCTAssertEqual(care.smart.suggestedFileCount, 1)
        XCTAssertFalse(care.isPartial)
        XCTAssertTrue(FileManager.default.fileExists(atPath: home.appending(path: "Downloads/B").path))
    }

    func testOptionalChecksDistinguishUnavailableSkippedAndOff() async throws {
        let home = try prepare()
        let options = CareOptions(includeMail: true, includeUpdates: true, includeIntegrity: false)
        let care = try await Self.scan(home, options: options, catalog: AppCatalog { throw URLError(.notConnectedToInternet) },
                                       running: ["com.apple.mail", "com.google.Chrome"])
        let checks = Dictionary(uniqueKeysWithValues: care.checks.map { ($0.id, $0) })
        XCTAssertTrue(care.isPartial)
        XCTAssertEqual(checks[.updates]?.status, .unavailable)
        XCTAssertEqual(checks[.integrity]?.status, .off)
        XCTAssertEqual(checks[.mail]?.status, .unavailable)
        XCTAssertEqual(checks[.browser]?.status, .partial)
        XCTAssertEqual(checks[.browser]?.count, 0)
        XCTAssertEqual(checks[.duplicates]?.status, .complete)
    }

    func testOptInUpdateAndExclusionsStayIndependent() async throws {
        let home = try prepare()
        let catalog = AppCatalog {
            Data(#"""
            [{"token":"rectangle","tap":"homebrew/cask","disabled":false,"deprecated":false,"version":"2",
              "artifacts":[{"app":["Example.app"]},{"zap":[{"trash":["~/Library/Preferences/org.example.App.plist"]}]}]}]
            """#.utf8)
        }
        let ignored = IgnoreList(paths: ["Downloads", "Library/Caches/Google"].map { home.appending(path: $0).path })
        let care = try await Self.scan(home, options: CareOptions(includeUpdates: true), catalog: catalog, ignoring: ignored)
        let checks = Dictionary(uniqueKeysWithValues: care.checks.map { ($0.id, $0) })
        XCTAssertEqual(checks[.updates]?.count, 1)
        XCTAssertNil(care.updates?.rows.first?.upgrade)
        let versions = try XCTUnwrap(care.updates)
        XCTAssertEqual(versions.rows.first?.app.declaresSparkle, true)
        XCTAssertEqual(versions.rows.first?.releaseNotes?.host, "github.com")
        XCTAssertEqual(CareCheck.updates(versions.excluding(["org.example.app"]), enabled: true).count, 0)
        XCTAssertEqual(checks[.browser]?.count, 0)
        XCTAssertEqual(checks[.files]?.status, .unavailable)
        XCTAssertEqual(checks[.duplicates]?.status, .unavailable)
        XCTAssertTrue(care.isPartial)
    }

    func testCancellationDoesNotReturnPartialResults() async throws {
        let home = try prepare()
        let job = Task {
            try await Self.scan(home) { phase, _ in
                if phase == CareTool.integrity.rawValue { withUnsafeCurrentTask { $0?.cancel() } }
            }
        }
        do { _ = try await job.value; XCTFail("Cancelled scan returned a report") }
        catch is CancellationError {}
    }

    func testUnknownAndDisabledLaunchSettingsAreNeverCountedAsEnabled() async throws {
        let home = try prepare()
        for (label, disabled) in [("org.example.unknown", "yes" as Any), ("org.example.disabled", true as Any)] {
            let item: [String: Any] = ["Label": label, "Disabled": disabled, "Program": home.appending(path: "missing").path]
            let data = try PropertyListSerialization.data(fromPropertyList: item, format: .binary, options: 0)
            try data.write(to: home.appending(path: "Library/LaunchAgents/\(label).plist"))
        }
        let care = try await Self.scan(home)
        XCTAssertEqual(care.startupFlags.map(\.label), ["org.example.missing"])
        XCTAssertEqual(care.checks.first { $0.id == .agents }?.count, 1)
        XCTAssertEqual(care.checks.first { $0.id == .startup }?.status, .partial)
    }

    func testHeavyAppThresholdsRequireComparableCPUSamples() {
        func reading(_ time: UInt64, _ ticks: UInt64, memory: Int64 = 0, start: UInt64 = 1) -> AppUsage {
            AppUsage(pid: 123, startSeconds: start, startMicros: 1, sampled: time, busy: ticks, residentBytes: memory)
        }
        let previous = reading(100, 100)
        XCTAssertNil(CareApp.review(name: "Idle", previous: previous, current: reading(200, 179)))
        XCTAssertNil(CareApp.review(name: "Relaunched", previous: previous, current: reading(200, 180, start: 2)))
        XCTAssertEqual(CareApp.review(name: "Busy", previous: previous, current: reading(200, 180))?.cpu, 0.8)
        XCTAssertNotNil(CareApp.review(name: "Large", previous: nil, current: reading(200, 101, memory: 1_073_741_824)))
    }
}
