import Foundation
import XCTest
@testable import CoveCore

final class AIStorageTests: XCTestCase {
    private let fm = FileManager.default
    private let blobID = String(repeating: "a", count: 64)
    private let revision = String(repeating: "b", count: 40)
    private let hub = ".cache/huggingface/hub/models--org--Model"
    private let studio = ".lmstudio/models/lmstudio-community/Example-GGUF"

    @discardableResult
    private func write(_ root: URL, _ name: String, _ text: String = "test") throws -> URL {
        let url = root.appending(path: name, directoryHint: .notDirectory)
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
        return url
    }

    private func cache(_ root: URL) throws -> URL {
        let dir = root.appending(path: hub, directoryHint: .isDirectory)
        try write(dir, "blobs/" + blobID)
        try write(dir, "refs/main", revision)
        try write(dir, ".no_exist/" + revision + "/weights.bin", "")
        let snapshot = dir.appending(path: "snapshots/" + revision)
        try fm.createDirectory(at: snapshot, withIntermediateDirectories: true)
        try fm.createSymbolicLink(atPath: snapshot.appending(path: "model.safetensors").path,
                                  withDestinationPath: "../../blobs/" + blobID)
        return dir
    }

    func testOnlyReviewedModelMovesAndOllamaRemainsReadOnly() throws {
        let root = try fixture()
        let storage = AIStorage(home: root)
        XCTAssertTrue(try storage.scan { _ in false }.items.isEmpty)
        let model = try cache(root)
        let weight = try write(root, studio + "/Example-Q4.gguf", "GGUFmodel")
        let shared = try write(root, ".ollama/models/blobs/sha256-example")
        try write(root, ".cache/huggingface/token")
        try write(root, ".lmstudio/models/Local/Custom-GGUF/only-copy.gguf", "GGUFmodel")
        let report = try storage.scan { _ in false }
        XCTAssertEqual(Set(report.items.map(\.url)), [model, weight.deletingLastPathComponent()])
        let rules = IgnoreList(paths: [weight.path, shared.path])
        let kept = try storage.scan(ignoring: rules) { _ in false }
        XCTAssertNil(kept.ollama)
        XCTAssertEqual(kept.items.map(\.url), [model])
        let store = try XCTUnwrap(report.ollama)
        XCTAssertGreaterThan(store.bytes ?? 0, 0)
        let selected = try XCTUnwrap(report.items.first { $0.url == model })
        let moved = root.appending(path: "moved")
        let receipts = storage.clean([selected, store], isRunning: { _ in false }) { url in
            XCTAssertEqual(url, model)
            try fm.moveItem(at: url, to: moved)
        }
        XCTAssertNil(receipts[0].failure)
        XCTAssertNotNil(receipts[1].failure)
        XCTAssertTrue(fm.fileExists(atPath: moved.appending(path: "blobs/" + blobID).path))
        XCTAssertTrue(fm.fileExists(atPath: shared.path))
        XCTAssertTrue(fm.fileExists(atPath: weight.path))
    }

    func testOpenFileRunningAppAndChangedFolderPreventMoves() throws {
        let root = try fixture()
        let storage = AIStorage(home: root)
        let file = try write(root, studio + "/Example-Q4.gguf", "GGUFmodel")
        let active = try storage.scan { $0 == "ai.elementlabs.lmstudio" }
        XCTAssertTrue(active.running)
        XCTAssertTrue(active.items.isEmpty)
        let selected = try storage.scan { _ in false }.items
        XCTAssertEqual(selected.count, 1)
        let fail: (URL) -> Void = { _ in XCTFail("Unexpected move") }
        XCTAssertNotNil(storage.clean(selected, isRunning: { _ in true }, move: fail).first?.failure)
        let open = try FileHandle(forReadingFrom: file)
        defer { try? open.close() }
        XCTAssertNotNil(storage.clean(selected, isRunning: { _ in false }, move: fail).first?.failure)
        try open.close()
        try write(root, studio + "/Example-Q8.gguf", "GGUFchanged")
        XCTAssertNotNil(storage.clean(selected, isRunning: { _ in false }, move: fail).first?.failure)
        try write(root, studio + "/private.txt")
        XCTAssertTrue(try storage.scan { _ in false }.items.isEmpty)
    }

    func testRejectsIncompleteDownloadsExternalLinksAndRepositories() throws {
        let root = try fixture()
        let storage = AIStorage(home: root)
        let model = try cache(root)
        let incomplete = try write(model, "blobs/partial.incomplete")
        try write(root, studio + "/fake.gguf")
        try write(root, ".lmstudio/models/bartowski/Test-GGUF/Test-00001-of-00002.gguf", "GGUFsplit")
        XCTAssertTrue(try storage.scan { _ in false }.items.isEmpty)
        try fm.removeItem(at: incomplete)
        let snapshot = model.appending(path: "snapshots/" + revision)
        let link = snapshot.appending(path: "extra")
        try fm.createSymbolicLink(atPath: link.path, withDestinationPath: "/Users/Shared/elsewhere")
        XCTAssertTrue(try storage.scan { _ in false }.items.isEmpty)
        try fm.removeItem(at: link)
        try write(model.deletingLastPathComponent(), ".git")
        XCTAssertTrue(try storage.scan { _ in false }.items.isEmpty)
    }
}
