import Foundation
import os
import XCTest
@testable import CoveCore

final class AppPrivacyTests: XCTestCase {
    private struct Sample: Sendable {
        let home: URL
        var root: URL { home.appending(path: "Shared", directoryHint: .isDirectory) }
        var app: URL { root.appending(path: "Sample.app", directoryHint: .isDirectory) }
        var executable: URL { app.appending(path: "Contents/MacOS/Sample") }

        func install(id: String = "org.example.Sample", keys: [String: Any] = ["NSCameraUsageDescription": "Calls"]) throws {
            let plist: [String: Any] = ["CFBundleIdentifier": id, "CFBundlePackageType": "APPL",
                                       "CFBundleExecutable": "Sample", "CFBundleShortVersionString": "1.0"]
            try FileManager.default.createDirectory(at: executable.deletingLastPathComponent(),
                                                    withIntermediateDirectories: true)
            let data = try PropertyListSerialization.data(fromPropertyList: plist.merging(keys) { _, new in new },
                                                           format: .binary, options: 0)
            try data.write(to: app.appending(path: "Contents/Info.plist"), options: .atomic)
            try Data("fixture".utf8).write(to: executable)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path)
        }

        func privacy(copies: [URL]? = nil, running: Bool = false,
                     run: @escaping @Sendable ([String]) throws -> Void = { _ in XCTFail("Unexpected reset") }) -> AppPrivacy {
            AppPrivacy(applications: Applications(home: home, applications: root),
                       registrations: { _ in copies ?? [app] }, isRunning: { _ in running }, run: run)
        }
    }

    func testDeclarationsAreGroupedByServiceWithoutAssumingPermission() throws {
        let sample = Sample(home: try fixture())
        try sample.install(keys: [
            "NSCameraUsageDescription": "\nMake\t video\u{202e} calls\n", "NSMicrophoneUsageDescription": false,
            "NSCalendarsFullAccessUsageDescription": "Read events", "NSCalendarsWriteOnlyAccessUsageDescription": "Add events",
            "NSPhotoLibraryUsageDescription": "Read photos", "NSPhotoLibraryAddUsageDescription": "Save an image",
            "NSContactsUsageDescription": "  ", "NSLocationUsageDescription": "Maps",
            "NSLocalNetworkUsageDescription": "Connect", "NSFakeUsageDescription": "Ignore"
        ])
        let service = sample.privacy()
        let report = try service.scan()
        XCTAssertEqual(report.scanned, 1)
        XCTAssertEqual(report.skipped, 0)
        XCTAssertEqual(report.declarations.map(\.category), [.camera, .calendars, .photos, .photosAdd, .location, .localNetwork])
        XCTAssertEqual(report.declarations.first?.purpose, "Make video calls")
        XCTAssertEqual(report.declarations.first { $0.category == .calendars }?.purpose, "Read events · Add events")
        for item in report.declarations.suffix(2) {
            XCTAssertNotNil(item.blocked)
            XCTAssertThrowsError(try service.reset(item))
        }
    }

    func testOnlySelectedServiceAndAppReachTheRunner() throws {
        let sample = Sample(home: try fixture())
        try sample.install(keys: [
            "NSCameraUsageDescription": "Calls", "NSContactsUsageDescription": "Contacts",
            "NSPhotoLibraryAddUsageDescription": "Add", "NSDownloadsFolderUsageDescription": "Import"
        ])
        let calls = OSAllocatedUnfairLock(initialState: [[String]]())
        let service = sample.privacy { args in calls.withLock { $0.append(args) } }
        let items = try service.scan().declarations
        XCTAssertTrue(calls.withLock { $0.isEmpty })
        for category in [PrivacyCategory.contacts, .photosAdd, .downloads] {
            try service.reset(XCTUnwrap(items.first { $0.category == category }))
        }
        XCTAssertEqual(calls.withLock { $0 }, ["AddressBook", "PhotosAdd", "SystemPolicyDownloadsFolder"].map {
            ["reset", $0, "org.example.Sample"]
        })
        let failing = sample.privacy { _ in throw CocoaError(.fileWriteNoPermission) }
        XCTAssertThrowsError(try failing.reset(XCTUnwrap(items.first)))
    }

    func testRunningDuplicateAndUnregisteredCopiesBlockEvenAfterReview() throws {
        let sample = Sample(home: try fixture())
        try sample.install()
        let item = try XCTUnwrap(sample.privacy().scan().declarations.first)
        let other = sample.root.appending(path: "Another.app")
        for service in [sample.privacy(running: true), sample.privacy(copies: []),
                        sample.privacy(copies: [other]), sample.privacy(copies: [sample.app, other])] {
            XCTAssertNotNil(try service.scan().declarations.first?.blocked)
            XCTAssertThrowsError(try service.reset(item))
        }
        try FileManager.default.copyItem(at: sample.app, to: other)
        XCTAssertThrowsError(try sample.privacy().reset(item))
        XCTAssertTrue(try sample.privacy().scan().declarations.allSatisfy { $0.blocked != nil })
    }

    func testVendorCopyAfterReviewBlocksPrivacyResetEvenWhenIgnored() throws {
        let sample = Sample(home: try fixture())
        try sample.install()
        let service = sample.privacy()
        let item = try XCTUnwrap(service.scan().declarations.first)
        let vendor = sample.root.appending(path: "Vendor", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: vendor, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: sample.app, to: vendor.appending(path: "Archive.app"))
        XCTAssertThrowsError(try service.reset(item))
        let review = try service.scan()
        XCTAssertEqual(review.scanned, 2)
        XCTAssertTrue(review.declarations.allSatisfy { $0.blocked != nil })
        let filtered = try service.scan(ignoring: .init(paths: [vendor.path]))
        XCTAssertEqual(filtered.scanned, 1)
        XCTAssertThrowsError(try service.reset(XCTUnwrap(filtered.declarations.first)))
    }

    func testHiddenCopyAppearingAfterReviewBlocksReset() throws {
        let sample = Sample(home: try fixture())
        try sample.install()
        let service = sample.privacy()
        let item = try XCTUnwrap(service.scan().declarations.first)
        try FileManager.default.copyItem(at: sample.app, to: sample.root.appending(path: ".Backup.app"))
        XCTAssertThrowsError(try service.reset(item))
    }

    func testStalePlistsAndReplacedExecutablesBlockReset() throws {
        let sample = Sample(home: try fixture())
        try sample.install()
        let service = sample.privacy()
        let item = try XCTUnwrap(service.scan().declarations.first)
        let plist = sample.app.appending(path: "Contents/Info.plist")
        try Data(contentsOf: plist).write(to: plist, options: .atomic)
        XCTAssertThrowsError(try service.reset(item))
        let refreshed = try XCTUnwrap(service.scan().declarations.first)
        try Data("replaced".utf8).write(to: sample.executable, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: sample.executable.path)
        XCTAssertThrowsError(try service.reset(refreshed))
    }

    func testSystemAndUnsafeIdentifiersNeverReachRunner() throws {
        let sample = Sample(home: try fixture())
        for id in ["com.apple.Finder", "ORG.DiskCove.APP", "org.example/invalid", "All", ""] {
            try sample.install(id: id)
            XCTAssertTrue(try sample.privacy().scan().declarations.isEmpty)
        }
        try sample.install(id: "-option.example")
        let blocked = try XCTUnwrap(sample.privacy().scan().declarations.first)
        XCTAssertNotNil(blocked.blocked)
        XCTAssertThrowsError(try sample.privacy().reset(blocked))
    }
}
