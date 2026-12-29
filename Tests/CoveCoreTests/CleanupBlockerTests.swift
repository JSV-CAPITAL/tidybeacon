import Foundation
import XCTest
@testable import CoveCore

final class CleanupBlockerTests: XCTestCase {
    func testRejectsSelfAndInvalidProcesses() {
        for pid in [0, 1, getpid()] {
            XCTAssertNil(CleanupBlocker.capture(pid: pid, checked: .now))
        }
    }

    func testReopenRequiresOriginalInstallationExecutableAndResources() throws {
        let home = try fixture()
        let root = home.appending(path: "Applications")
        let applications = Applications(home: home, applications: root)
        let app = root.appending(path: "Holder.app")
        let contents = app.appending(path: "Contents")
        let binary = contents.appending(path: "MacOS/Holder")
        let resource = contents.appending(path: "Resources/Note")
        let fm = FileManager.default
        for child in [binary, resource] {
            try fm.createDirectory(at: child.deletingLastPathComponent(), withIntermediateDirectories: true)
        }
        try Data("original".utf8).write(to: resource)
        let info = ["CFBundleIdentifier": "org.example.Holder", "CFBundlePackageType": "APPL",
                    "CFBundleExecutable": "Holder", "CFBundleVersion": "1"]
        try PropertyListEncoder().encode(info).write(to: contents.appending(path: "Info.plist"))
        try fm.copyItem(at: URL(fileURLWithPath: "/usr/bin/true"), to: binary)
        let sign = Process()
        sign.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
        sign.arguments = ["--force", "--sign", "-", "--timestamp=none", app.path]
        try sign.run()
        sign.waitUntilExit()
        XCTAssertEqual(sign.terminationStatus, 0)
        let reviewed = try XCTUnwrap(applications.inspect(app))
        func seal(_ url: URL) -> Data? {
            CleanupBlocker.installationSeal(reviewed, executable: url, applications: applications)
        }
        let original = try XCTUnwrap(seal(binary))
        XCTAssertNil(seal(home.appending(path: "Holder")))
        XCTAssertNil(CleanupBlocker.installationSeal(reviewed, executable: binary,
            applications: Applications(home: root, applications: root.appending(path: "Other"))))
        try Data("changed".utf8).write(to: resource)
        XCTAssertNil(seal(binary))
        try Data("original".utf8).write(to: resource)
        XCTAssertEqual(seal(binary), original)
        try Data(contentsOf: binary).write(to: binary, options: .atomic)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: binary.path)
        XCTAssertNil(seal(binary))
    }
}
