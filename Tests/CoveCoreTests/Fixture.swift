import Foundation
import XCTest

extension XCTestCase {
    func fixture() throws -> URL {
        let fm = FileManager.default
        let temp = ProcessInfo.processInfo.environment["DISKCOVE_TEST_DIR"] ?? fm.temporaryDirectory.path
        // Foundation can shorten /private/var to /var, a symlink rejected by O_NOFOLLOW_ANY.
        let path = try XCTUnwrap(realpath(temp, nil))
        defer { free(path) }
        let home = URL(fileURLWithFileSystemRepresentation: path, isDirectory: true, relativeTo: nil)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: home, withIntermediateDirectories: false)
        addTeardownBlock { try FileManager.default.removeItem(at: home) }
        return home
    }
}
