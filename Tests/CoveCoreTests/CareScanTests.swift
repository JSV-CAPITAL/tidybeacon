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
                             running: Set<String> = [], ignoring: IgnoreList = .init(), advanced: AdvancedStorage? = nil,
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
            }, startup: startup, leftovers: Leftovers(home: home, applications: apps), catalog: catalog,
            advancedStorage: advanced, isRunning: { id in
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
        XCTAssertEqual(checks[.malware]?.status, .off)
        XCTAssertEqual(checks[.similar]?.status, .off)
        XCTAssertEqual(checks[.updates]?.status, .off)
        XCTAssertEqual(checks[.mail]?.status, .off)
        XCTAssertEqual(checks[.trash]?.status, .off)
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

    func testSelectedScopesDistinguishPartialUnavailableAndDisabled() async throws {
        let home = try prepare()
        let blocked = home.appending(path: "Library", directoryHint: .isDirectory)
        let downloads = home.appending(path: "Downloads", directoryHint: .isDirectory)
        for (roots, status) in [([downloads, blocked], CareStatus.partial), ([blocked], .unavailable), ([], .off)] {
            let care = try await Self.scan(home, options: .init(fileFolders: roots, includeSimilar: true))
            for tool in [CareTool.files, .duplicates, .similar] {
                XCTAssertEqual(care.checks.first { $0.id == tool }?.status, status)
            }
            XCTAssertEqual(care.smart.isPartial, !roots.isEmpty)
            XCTAssertEqual(care.smart.coverage.count, roots.count)
            XCTAssertEqual(care.smart.files?.roots, roots.count == 2 ? [downloads] : nil)
            XCTAssertFalse(care.cleanup.sections.contains { $0.id == .copies })
        }
    }

    func testOptionalChecksDistinguishUnavailableSkippedAndOff() async throws {
        let home = try prepare()
        let options = CareOptions(includeMail: true, includeUpdates: true, includeIntegrity: false, includeMalware: true)
        let care = try await Self.scan(home, options: options, catalog: AppCatalog { throw URLError(.notConnectedToInternet) },
                                       running: ["com.apple.mail", "com.google.Chrome"])
        let checks = Dictionary(uniqueKeysWithValues: care.checks.map { ($0.id, $0) })
        XCTAssertTrue(care.isPartial)
        XCTAssertEqual(checks[.updates]?.status, .unavailable)
        XCTAssertEqual(checks[.integrity]?.status, .off)
        XCTAssertEqual(checks[.malware]?.status, .unavailable)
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

    func testAdvancedIsManualRespectsFolderScopeAndRechecksTheSelection() async throws {
        let home = try prepare()
        let path = home.appending(path: "Downloads/Unused.pkg.crdownload")
        try Data(repeating: 65, count: 4096).write(to: path)
        let old = AdvancedStorage(home: home, now: { Date().addingTimeInterval(45 * 86_400) })
        let baseline = try await Self.scan(home, advanced: old)
        XCTAssertEqual(baseline.checks.first(where: { $0.id == .advanced })?.status, .off)
        var options = CareOptions(fileFolders: [])
        options.includeAdvanced = true
        let excluded = try await Self.scan(home, options: options, advanced: old)
        XCTAssertNil(excluded.cleanup.plan(selecting: [path]))
        options.fileFolders = nil
        let included = try await Self.scan(home, options: options, advanced: old)
        XCTAssertEqual(included.checks.first(where: { $0.id == .advanced })?.count, 1)
        let plan = try XCTUnwrap(included.cleanup.plan(selecting: [path]))
        XCTAssertEqual(plan.sections.map(\.id), [.advanced])
        let section = try XCTUnwrap(plan.sections.first)
        let insight = section.insight(for: try XCTUnwrap(section.items.first))
        XCTAssertEqual(insight.source, AdvancedStorage.Kind.installer.rawValue)
        XCTAssertEqual(insight.recovery, .receipt)
        XCTAssertFalse(SmartCleanup.Category.advanced.recommended)
        try Data("New download".utf8).write(to: path, options: .atomic)
        let result = plan.execute(ignoring: .init(), browsers: BrowserStorage(home: home), xcode: XcodeStorage(home: home),
            mail: MailDownloads(home: home), isRunning: { _ in false }, xcodeIsBusy: { false }, shouldStop: { false },
            progress: { _, _ in }, moveFile: { _ in XCTFail("Changed file"); return nil }, moveFolder: { _ in XCTFail("Folder"); return nil })
        XCTAssertEqual(result.map(\.failed), [true])
    }

    func testTrashIsMeasuredSeparatelyAndCannotEnterSmartCleanup() async throws {
        let home = try prepare()
        let bin = home.appending(path: ".Trash")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: false)
        let item = bin.appending(path: "discard.txt")
        try Data(repeating: 45, count: 16_384).write(to: item)
        var options = CareOptions()
        options.includeTrash = true
        let report = try await Self.scan(home, options: options)
        let check = try XCTUnwrap(report.checks.first { $0.id == .trash })
        XCTAssertEqual(check.count, 1)
        XCTAssertEqual(check.bytes, FileItem.capture(item)?.allocated)
        XCTAssertNil(report.cleanup.plan(selecting: [item]))
        XCTAssertTrue(FileManager.default.fileExists(atPath: item.path))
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
        func review(_ ticks: UInt64, memory: Int64 = 0, start: UInt64 = 1, helper: Int64? = nil) -> CareApp? {
            let apps: ProcessReport.Applications = [123: ("Editor", "/Applications/Editor.app")]
            let old = AppUsage(pid: 123, startSeconds: 1, startMicros: 1, sampled: 100, busy: 100, residentBytes: 0)
            let first = ProcessReport(apps: apps, samples: [123: old], previous: nil, date: .now) { _ in nil }
            let main = AppUsage(pid: 123, startSeconds: start, startMicros: 1, sampled: 200, busy: ticks, residentBytes: memory)
            var samples = [main.pid: main]
            if let helper {
                samples[124] = AppUsage(pid: 124, startSeconds: 2, startMicros: 1, sampled: 200,
                                        busy: 0, residentBytes: helper, parent: 123)
            }
            let report = ProcessReport(apps: apps, samples: samples, previous: first, date: first.date + 1) { _ in
                "/Applications/Editor.app/Contents/Helper"
            }
            return report.apps.first.flatMap(CareApp.review)
        }
        XCTAssertNil(review(179))
        XCTAssertNil(review(180, start: 2))
        XCTAssertEqual(review(180)?.cpu, 0.8)
        XCTAssertNotNil(review(101, memory: 1_073_741_824, start: 2))
        XCTAssertEqual(review(100, memory: 1_073_741_823, helper: 1)?.residentBytes, 1_073_741_824)
        XCTAssertEqual(CareCheck.running([], skipped: 0, incomplete: true).status, .partial)
    }
}
