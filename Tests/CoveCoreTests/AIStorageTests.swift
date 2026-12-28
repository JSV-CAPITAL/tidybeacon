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

    func testRepeatedHubWeightIDsRequireMatchingSizesAndWorkAcrossFamilies() throws {
        let root = try fixture()
        let first = try cache(root)
        let storage = AIStorage(home: root)
        let other = first.deletingLastPathComponent().appending(path: "models--another--Test", directoryHint: .isDirectory)
        let blob = try write(other, "blobs/" + blobID)
        let snapshot = other.appending(path: "snapshots/" + revision)
        try fm.createDirectory(at: snapshot, withIntermediateDirectories: true)
        try fm.createSymbolicLink(atPath: snapshot.appending(path: "model.tflite").path,
                                  withDestinationPath: "../../blobs/" + blobID)
        let report = try storage.scan { _ in false }
        XCTAssertEqual(report.repeatedWeights, [first, other])
        XCTAssertEqual(report.possibleCopies, [first, other])
        try Data("different".utf8).write(to: blob)
        XCTAssertTrue(try storage.scan { _ in false }.possibleCopies.isEmpty)
    }

    func testCancelledModelRetryChecksRunningStateAndTreeWithoutMovingAnything() throws {
        let root = try fixture()
        let weight = try write(root, studio + "/Example-Q4.gguf", "GGUFmodel")
        let storage = AIStorage(home: root)
        let item = try XCTUnwrap(storage.scan { _ in false }.items.first)
        let results = FileUseChecks.$current.withValue(FileUseChecks(shouldStop: { true })) {
            storage.clean([item], isRunning: { _ in false }) { _ in XCTFail("Unexpected move") }
        }.map(ActivityRecord.tool)
        XCTAssertEqual(results.first?.fileUseFailure, .cancelled)
        let group = try XCTUnwrap(CleanupRetry.files(.ai, [item], results: results).first)
        func review(running: Bool) throws -> CleanupRetry.Review? {
            try group.review(ignoring: .init(), history: nil,
                             applications: Applications(home: root, applications: root.appending(path: "Apps")),
                             isRunning: { _ in running }, isKnown: { _ in false })
        }
        XCTAssertEqual(try review(running: false)?.count, 1)
        XCTAssertNil(try review(running: true))
        try Data("GGUFother".utf8).write(to: weight, options: .atomic)
        XCTAssertNil(try review(running: false))
        XCTAssertEqual(try Data(contentsOf: weight), Data("GGUFother".utf8))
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

    func testModelComparisonsMatchWeightSizesAndNeverTreatSharedOllamaTagsAsCopies() throws {
        let root = try fixture()
        let storage = AIStorage(home: root)
        let model = try cache(root)
        let other = try write(root, ".lmstudio/models/bartowski/Example-GGUF/test.gguf", "GGUF1234")
        let weight = try write(root, studio + "/file.gguf", "GGUFabcd")
        try write(root, ".lmstudio/models/TheBloke/Example-GGUF/test.gguf", "GGUFdifferent")
        try write(root, ".lmstudio/models/TheBloke/Different-GGUF/test.gguf", "GGUF1234")
        let manifests = ".ollama/models/manifests/registry.ollama.ai/library/sample/"
        let manifest = #"{"layers":[{"mediaType":"application/vnd.ollama.image.model","digest":"sha256:\#(blobID)","size":4}]}"#
        try write(root, ".ollama/models/blobs/sha256-" + blobID)
        try write(root, manifests + "latest", manifest)
        try write(root, manifests + "v1", manifest)
        try write(root, manifests + "broken", manifest.replacingOccurrences(of: blobID, with: "../../other"))
        try write(root, manifests + "partial", manifest.replacingOccurrences(of: ":4", with: ":5"))
        let report = try storage.scan { _ in false }
        XCTAssertEqual(report.possibleCopies, [weight.deletingLastPathComponent(), other.deletingLastPathComponent()])
        XCTAssertEqual(report.comparisons.filter(\.shared).count, 2)
        XCTAssertEqual(report.comparisons.first { $0.url == model }?.weightBytes, 4)
        XCTAssertEqual(report.comparisons.count, report.items.count + 2)
        XCTAssertFalse(report.items.contains { $0.url.path.contains("/.ollama/") })
    }

    func testOnlyIdleStaleGeneratedAssistantCachesCanMove() throws {
        let root = try fixture()
        let storage = AIStorage(home: root, now: { Date().addingTimeInterval(31 * 86_400) })
        let web = "Library/Application Support/Cursor/Code Cache/js"
        let index = try write(root, web + "/index")
        try write(root, web + "/0123456789abcdef_0")
        let network = try write(root, "Library/Caches/com.google.GeminiMacOS/Cache.db")
        try write(root, "Library/Caches/com.google.GeminiMacOS/fsCachedData/" + UUID().uuidString)
        try write(root, "Library/Application Support/Claude/GPUCache/index")
        try write(root, "Library/Application Support/Claude/GPUCache/credentials.json")
        let log = try write(root, "Library/Logs/Codex/session.log")
        try write(root, ".gemini/tmp/sample/chats/session.json")
        try write(root, ".codex/evidence/keep")
        try write(root, ".codex/sessions/chat")
        try write(root, ".claude/projects/repository/chat")
        try write(root, "Library/Application Support/Cursor/User/workspaceStorage/session")
        XCTAssertTrue(try AIStorage(home: root).assistantFiles { _ in false }.items.isEmpty)
        XCTAssertTrue(try storage.assistantFiles { _ in true }.items.isEmpty)
        let ignored = IgnoreList(paths: [index.path, network.path])
        XCTAssertTrue(try storage.assistantFiles(ignoring: ignored) { _ in false }.items.isEmpty)
        let scanner = CoveCore.Scanner(home: root)
        XCTAssertFalse(scanner.permitsMove(from: network.deletingLastPathComponent(), scope: .cleanup))
        XCTAssertFalse(scanner.permitsMove(from: log.deletingLastPathComponent(), scope: .cleanup))
        let report = try storage.assistantFiles { _ in false }
        XCTAssertEqual(Set(report.items.map(\.url)), [index.deletingLastPathComponent(), network.deletingLastPathComponent()])
        XCTAssertEqual(Set(report.protected.map { $0.url.lastPathComponent }), ["Codex", "tmp", "GPUCache"])
        let refuse: (URL) -> Void = { _ in XCTFail("Protected data must never move") }
        XCTAssertEqual(storage.clean(report.protected, isRunning: { _ in false }, move: refuse).compactMap(\.failure).count, 3)
        XCTAssertEqual(storage.clean(report.items, isRunning: { _ in true }, move: refuse).compactMap(\.failure).count, 2)
        let selected = try XCTUnwrap(report.items.first { $0.url == index.deletingLastPathComponent() })
        let handle = try FileHandle(forReadingFrom: index)
        defer { try? handle.close() }
        XCTAssertNotNil(storage.clean([selected], isRunning: { _ in false }, move: refuse).first?.failure)
        try handle.close()
        try write(root, web + "/fedcba9876543210_1")
        XCTAssertNotNil(storage.clean([selected], isRunning: { _ in false }, move: refuse).first?.failure)
        let link = index.deletingLastPathComponent().appending(path: "1000000000000000_0")
        try fm.createSymbolicLink(at: link, withDestinationURL: log)
        let clean = try storage.assistantFiles { _ in false }.items
        XCTAssertEqual(clean.map(\.url), [network.deletingLastPathComponent()])
        let destination = root.appending(path: "simulated-bin")
        let result = storage.clean(clean, isRunning: { _ in false }) { try fm.moveItem(at: $0, to: destination) }
        XCTAssertNil(try XCTUnwrap(result.first).failure)
        XCTAssertTrue(fm.fileExists(atPath: log.path))
        XCTAssertTrue(fm.fileExists(atPath: index.path))
        XCTAssertTrue(fm.fileExists(atPath: destination.appending(path: "Cache.db").path))
    }
}
