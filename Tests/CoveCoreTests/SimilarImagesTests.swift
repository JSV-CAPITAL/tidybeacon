import CoreGraphics
import ImageIO
import XCTest
@testable import CoveCore

final class SimilarImagesTests: XCTestCase {
    private func image(_ dir: URL, _ name: String, width: Int = 320, inverted: Bool = false,
                       red: Bool = false, flat: Bool = false) throws -> FileItem {
        let url = dir.appending(path: name)
        let space = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
        let canvas = try XCTUnwrap(CGContext(data: nil, width: width, height: width / 2, bitsPerComponent: 8,
            bytesPerRow: 0, space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        canvas.scaleBy(x: CGFloat(width) / 16, y: CGFloat(width) / 16)
        for y in 0..<4 {
            for x in 0..<8 {
                let value: CGFloat = flat || ((x + y).isMultiple(of: 2) != inverted) ? 0.85 : 0.15
                canvas.setFillColor(red: value, green: red ? 0 : value, blue: red ? 0 : value, alpha: 1)
                canvas.fill(CGRect(x: x * 2, y: y * 2, width: 2, height: 2))
            }
        }
        let type = name.hasSuffix(".jpg") ? "public.jpeg" : "public.png"
        let output = try XCTUnwrap(CGImageDestinationCreateWithURL(url as CFURL, type as CFString, 1, nil))
        CGImageDestinationAddImage(output, try XCTUnwrap(canvas.makeImage()), nil)
        XCTAssertTrue(CGImageDestinationFinalize(output))
        return try XCTUnwrap(FileItem.capture(url))
    }

    func testGroupsResizedRecompressedImagesAndExcludesFlatInvertedAndRecoloredImages() throws {
        let dir = try fixture()
        let original = try image(dir, "original.png")
        let jpeg = try image(dir, "compressed.jpg", width: 160)
        let small = try image(dir, "small.PNG", width: 128)
        let files = try [original, jpeg, small, original, image(dir, "other.png", inverted: true),
                         image(dir, "red.png", red: true), image(dir, "flat.png", flat: true),
                         image(dir, "also-flat.png", flat: true)]
        let result = try SimilarImages.find(in: files)
        XCTAssertEqual(result.groups.count, 1)
        let group = try XCTUnwrap(result.groups.first)
        XCTAssertEqual(group.count, 3)
        XCTAssertEqual(Set(group), [original, jpeg, small])
        for a in group {
            for b in group { XCTAssertEqual(SimilarImages.matches(a, b), a != b) }
        }
        let preview = try XCTUnwrap(SimilarImages.preview(original, maxPixelSize: 64))
        XCTAssertEqual(preview.width, 320)
        XCTAssertEqual(preview.height, 160)
        XCTAssertLessThanOrEqual(preview.image.width, 64)
        XCTAssertNil(SimilarImages.preview(original, maxPixelSize: 0))
    }

    func testBrokenChangedAndLinkedImagesStayOutOfResults() throws {
        let dir = try fixture()
        let original = try image(dir, "original.png")
        let changed = try image(dir, "changed.png")
        let linked = try image(dir, "linked.png")
        let malformed = dir.appending(path: "broken.jpg")
        try Data("invalid".utf8).write(to: malformed)
        try Data("changed".utf8).write(to: changed.url)
        try FileManager.default.removeItem(at: linked.url)
        try FileManager.default.createSymbolicLink(at: linked.url, withDestinationURL: original.url)
        let result = try SimilarImages.find(in: [original, linked, changed, XCTUnwrap(FileItem.capture(malformed))])
        XCTAssertEqual(result.skipped, 3)
        XCTAssertTrue(result.groups.isEmpty)
        XCTAssertNil(SimilarImages.preview(linked, maxPixelSize: 64))
    }

    func testSmartComparisonAcrossFoldersExcludesEveryImageFromLargeFilePicks() throws {
        let home = try fixture()
        let pictures = home.appending(path: "Pictures", directoryHint: .isDirectory)
        let desktop = home.appending(path: "Desktop", directoryHint: .isDirectory)
        for dir in [pictures, desktop] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        }
        let first = try image(pictures, "first.png")
        let other = try image(desktop, "other.jpg", width: 160)
        for file in [first, other] {
            try FileManager.default.setAttributes([.modificationDate: Date.now - 130 * 86_400], ofItemAtPath: file.url.path)
        }
        try Data("invalid".utf8).write(to: desktop.appending(path: "broken.jpg"))
        let scanner = CoveCore.Scanner(home: home)
        let scan = try scanner.smartScan(fileFolders: [pictures, desktop], includeSimilar: true)
        XCTAssertEqual(scan.imageComparisonSkipped, 1)
        XCTAssertEqual(scan.comparisonSkipped, 0)
        XCTAssertTrue(scan.isPartial)
        XCTAssertEqual(scan.largeOrOld.count, 2)
        XCTAssertTrue(try SmartCleanup(smart: scan, browsers: [], mail: []).sections.isEmpty)
        let report = try XCTUnwrap(scan.similar)
        XCTAssertEqual(report.groups.first?.files.count, 2)
        XCTAssertEqual(try scanner.rescan(report).groups.first?.files.count, 2)
        XCTAssertNil(TrashPlan(report: report, selection: [first.url, other.url]))
        let plan = try XCTUnwrap(TrashPlan(report: report, selection: [other.url]))
        XCTAssertTrue(plan.comparesImages)
        XCTAssertNil(plan.execute { XCTAssertEqual($0, other.url) }.first?.failure)
        try Data("changed".utf8).write(to: first.url)
        XCTAssertNotNil(plan.execute { _ in XCTFail("Retained image changed") }.first?.failure)
    }

    func testReviewRequiresAKeeperAndRefusesChangedKeeper() throws {
        let home = try fixture()
        let dir = home.appending(path: "Pictures", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        let keep = try image(dir, "keep.png")
        let copy = try image(dir, "copy.jpg")
        let report = try CoveCore.Scanner(home: home).scan(.similar(dir))
        XCTAssertNil(TrashPlan(report: report, selection: [keep.url, copy.url]))
        let plan = try XCTUnwrap(TrashPlan(report: report, selection: [copy.url]))
        XCTAssertEqual(plan.keepers[copy.url], keep)
        XCTAssertNil(plan.execute { XCTAssertEqual($0, copy.url) }.first?.failure)
        try Data("changed".utf8).write(to: keep.url)
        XCTAssertNotNil(plan.execute { _ in XCTFail("Retained image changed") }.first?.failure)
    }
}
