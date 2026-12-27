import XCTest
@testable import CoveCore

final class SystemUpdateTests: XCTestCase {
    private let header = "Software Update Tool\n\nFinding available software\n"
    private let available = "Software Update found the following new or updated software:\n"
    private let macOS = """
        * Label: macOS Example 15.3-24D82
            Title: macOS Example 15.3, Version: 15.3, Size: 4429K, Recommended: YES, Action: restart,
        """

    func testAppleUpdateListIncludesBothRecommendedAndOptionalSoftware() throws {
        let tools = """
            - Label: Command Line Tools for Xcode-15.2
                Title: Command Line Tools for Xcode, Version: 15.2, Size: 139K, Recommended: NO,
            """
        let report = try SystemUpdateReport.parse(header + available + macOS + "\n" + tools)
        XCTAssertEqual(report.items.map(\.title), ["macOS Example 15.3", "Command Line Tools for Xcode"])
        XCTAssertEqual(report.items.map(\.version), ["15.3", "15.2"])
        XCTAssertEqual(report.items.map(\.restart), [true, false])
    }

    func testOnlyExplicitNoUpdatesResponseCanReportEmptyResults() throws {
        let none = "No new software available.\n"
        XCTAssertTrue(try SystemUpdateReport.parse(header + none).items.isEmpty)
        XCTAssertTrue(try SystemUpdateReport.parse(none + header).items.isEmpty)
        for text in ["", header, "Aucune mise à jour disponible.", header + "Error\n" + none,
                     available, available + "* Label: Test", available + macOS + "\n" + macOS,
                     available + macOS + "\n" + none, available + macOS + "\n- Label: Partial"] {
            XCTAssertThrowsError(try SystemUpdateReport.parse(text))
        }
    }

    func testRecheckReadsTheUpdatedVersionOnlyForTheSameApp() throws {
        let root = try fixture()
        let apps = Applications(home: root, applications: root)
        let contents = root.appending(path: "Example.app/Contents")
        let binary = contents.appending(path: "MacOS/Example")
        try FileManager.default.createDirectory(at: binary.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("fixture".utf8).write(to: binary)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: binary.path)
        func writePlist(_ version: String, id: String = "org.example.App") throws {
            let plist = try PropertyListSerialization.data(fromPropertyList: [
                "CFBundleIdentifier": id, "CFBundlePackageType": "APPL", "CFBundleExecutable": "Example",
                "CFBundleShortVersionString": version
            ], format: .binary, options: 0)
            try plist.write(to: contents.appending(path: "Info.plist"), options: .atomic)
        }
        try writePlist("1.0")
        let app = try XCTUnwrap(apps.scan().apps.first)
        try writePlist("2.0")
        XCTAssertEqual(apps.currentVersion(of: app), "2.0")
        try writePlist("2.0", id: "org.example.Other")
        XCTAssertNil(apps.currentVersion(of: app))
        try writePlist("2.0\nunexpected")
        XCTAssertNil(apps.currentVersion(of: app))
    }
}
