import Foundation
import XCTest
@testable import CoveCore

final class PublisherDiskImageCheckpointTests: XCTestCase {
    private typealias Image = PublisherDiskImage
    private let fm = FileManager.default
    private let device = "/dev/disk998s1"

    private func report(_ images: [[String: Any]] = []) throws -> Data {
        try PropertyListSerialization.data(fromPropertyList: ["images": images], format: .xml, options: 0)
    }

    private func entry(_ stage: URL, name: String = "random") -> [String: Any] {
        ["image-path": stage.appending(path: "release.dmg").path, "writeable": false, "owner-uid": getuid(),
         "system-entities": [["dev-entry": "/dev/disk998"],
                             ["dev-entry": device, "mount-point": stage.appending(path: "volumes/\(name)").path]]]
    }

    // Plain text and ordinary directories only. Tests supply a synthetic inventory and never call hdiutil.
    private func stageFixture() throws -> (URL, Image.Checkpoint) {
        let parent = try fixture()
        let stage = parent.appending(path: ".TidyBeacon-\(UUID().uuidString)", directoryHint: .isDirectory)
        let mounts = stage.appending(path: "volumes")
        for folder in [stage, mounts] {
            try fm.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        }
        let file = stage.appending(path: "release.dmg")
        let text = Data("checkpoint fixture".utf8)
        XCTAssertTrue(fm.createFile(atPath: file.path, contents: text, attributes: [.posixPermissions: 0o400]))
        let checkpoint = try Image.Checkpoint(parent: Stamp(XCTUnwrap(directoryInfo(parent))),
                                              stage: Stamp(XCTUnwrap(directoryInfo(stage))),
                                              container: Stamp(XCTUnwrap(directoryInfo(mounts))),
                                              image: Stamp(XCTUnwrap(metadata(file))), size: Int64(text.count))
        return (stage, checkpoint)
    }

    func testInventoryRequiresASingleExactAttachment() throws {
        let stage = URL(filePath: "/Applications/.TidyBeacon-Fixture", directoryHint: .isDirectory)
        let valid = entry(stage)
        let point = stage.appending(path: "volumes/random").path
        let found = try Image.attachment(in: report([valid]), stage: stage)
        XCTAssertEqual(found, Image.Attachment(path: point, device: device))
        XCTAssertNil(try Image.attachment(in: report(), stage: stage))
        XCTAssertThrowsError(try Image.attachment(in: report([valid, valid]), stage: stage))
        XCTAssertThrowsError(try Image.attachment(in: Data("malformed".utf8), stage: stage))
        for invalid in [
            ["writeable": true], ["owner-uid": getuid() &+ 1], ["shadow-path": "/example"],
            ["image-path": stage.appending(path: "different.dmg").path],
            ["image-path": "/another/release.dmg"],
            ["system-entities": [["dev-entry": device]]],
            ["system-entities": [["dev-entry": "/dev/not-a-disk", "mount-point": point]]],
            ["system-entities": [["dev-entry": device, "mount-point": "/Volumes/random"]]],
            ["system-entities": [["dev-entry": device, "mount-point": point],
                                 ["dev-entry": "/dev/disk998s2", "mount-point": point + "2"]]]
        ] as [[String: Any]] {
            let changed = valid.merging(invalid) { _, next in next }
            XCTAssertThrowsError(try Image.attachment(in: report([changed]), stage: stage))
        }
    }

    func testOnlyTheRecordedMountCanBeReviewedForEjection() throws {
        let (stage, pending) = try stageFixture()
        let inventory = try report([entry(stage)])
        let volume = stage.appending(path: "volumes/random")
        try fm.createDirectory(at: volume, withIntermediateDirectories: false)
        let root = try Stamp(XCTUnwrap(directoryInfo(volume)))
        let sample = Image.Volume(name: "random", device: device, root: root, mountID: 8, mediaID: 9)
        XCTAssertFalse(pending.mounted)
        XCTAssertThrowsError(try Image.inspect(pending, in: stage, report: inventory) { _ in sample })
        var saved = pending
        saved.volume = sample
        let restored = try JSONDecoder().decode(Image.Checkpoint.self, from: JSONEncoder().encode(saved))
        XCTAssertTrue(restored.mounted)
        XCTAssertEqual(try Image.inspect(restored, in: stage, report: inventory) { _ in sample }?.path, volume.path)
        XCTAssertThrowsError(try Image.inspect(restored, in: stage, report: inventory)) // Ordinary folder.
        for changed in [
            Image.Volume(name: "random", device: device, root: root, mountID: 8, mediaID: 10),
            Image.Volume(name: "random", device: device, root: root, mountID: 10, mediaID: 9),
            Image.Volume(name: "random", device: "/dev/disk999s1", root: root, mountID: 8, mediaID: 9),
            Image.Volume(name: "random", device: device, root: pending.parent, mountID: 8, mediaID: 9)
        ] {
            XCTAssertThrowsError(try Image.inspect(restored, in: stage, report: inventory) { _ in changed })
        }
        XCTAssertThrowsError(try Image.inspect(restored, in: stage, report: report()))
        let extra = stage.appending(path: "volumes/extra")
        try fm.createDirectory(at: extra, withIntermediateDirectories: false)
        XCTAssertThrowsError(try Image.inspect(restored, in: stage, report: inventory) { _ in sample })
        try fm.removeItem(at: volume)
        try fm.moveItem(at: extra, to: stage.appending(path: "elsewhere"))
        try fm.createSymbolicLink(at: volume, withDestinationURL: stage.appending(path: "elsewhere"))
        XCTAssertThrowsError(try Image.inspect(restored, in: stage, report: inventory) { _ in sample })
    }

    func testDetachedInspectionDistinguishesCleanupFromReplacements() throws {
        let (stage, saved) = try stageFixture()
        let image = stage.appending(path: "release.dmg")
        let mounts = stage.appending(path: "volumes")
        let snapshot = try report()
        XCTAssertNil(try Image.inspect(saved, in: stage, report: snapshot))
        XCTAssertThrowsError(try Image.inspect(saved, in: stage, report: report([entry(stage)])))
        try fm.removeItem(at: mounts)
        XCTAssertNil(try Image.inspect(saved, in: stage, report: snapshot))
        try fm.removeItem(at: image)
        XCTAssertNil(try Image.inspect(saved, in: stage, report: snapshot))
        XCTAssertTrue(try fm.contentsOfDirectory(atPath: stage.path).isEmpty)
        try fm.createDirectory(at: mounts, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        XCTAssertThrowsError(try Image.inspect(saved, in: stage, report: snapshot))
        try fm.removeItem(at: mounts)
        XCTAssertTrue(fm.createFile(atPath: image.path, contents: Data("checkpoint fixture".utf8),
                                    attributes: [.posixPermissions: 0o400]))
        XCTAssertThrowsError(try Image.inspect(saved, in: stage, report: snapshot))
    }

    func testLinksAndAliasedStageFailClosed() throws {
        let (stage, saved) = try stageFixture()
        let alias = stage.deletingLastPathComponent().appending(path: "alias")
        try fm.createSymbolicLink(at: alias, withDestinationURL: stage)
        XCTAssertThrowsError(try Image.inspect(saved, in: alias, report: report()))
        let image = stage.appending(path: "release.dmg")
        let copy = stage.appending(path: "copy")
        try fm.linkItem(at: image, to: copy)
        XCTAssertThrowsError(try Image.inspect(saved, in: stage, report: report()))
        try fm.removeItem(at: image)
        try fm.createSymbolicLink(at: image, withDestinationURL: copy)
        XCTAssertThrowsError(try Image.inspect(saved, in: stage, report: report()))
        XCTAssertEqual(try Data(contentsOf: copy), Data("checkpoint fixture".utf8))
    }
}
