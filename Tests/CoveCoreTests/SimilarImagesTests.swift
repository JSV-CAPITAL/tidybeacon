import CoreGraphics
import ImageIO
import XCTest
@testable import CoveCore

final class SimilarImagesTests: XCTestCase {
    private func image(_ dir: URL, _ name: String, width: Int = 320, inverted: Bool = false,
                       red: Bool = false, flat: Bool = false, variant: Int = 0, turn: Bool = false) throws -> FileItem {
        let url = dir.appending(path: name)
        let space = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
        let canvas = try XCTUnwrap(CGContext(data: nil, width: turn ? width/2 : width, height: turn ? width : width/2, bitsPerComponent: 8,
            bytesPerRow: 0, space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        if turn { canvas.translateBy(x: CGFloat(width/2), y: 0); canvas.rotate(by: .pi/2) }
        canvas.scaleBy(x: CGFloat(width) / 16, y: CGFloat(width) / 16)
        for y in 0..<4 {
            for x in 0..<8 {
                let value: CGFloat = flat || ((x + y).isMultiple(of: 2) != inverted) ? 0.85 : 0.15
                canvas.setFillColor(red: variant == 0 ? value : CGFloat(variant) / 10, green: red ? 0 : value, blue: red ? 0 : value, alpha: 1)
                canvas.fill(CGRect(x: x * 2, y: y * 2, width: 2, height: 2))
            }
        }
        let type = name.hasSuffix(".jpg") ? "public.jpeg" : "public.png"
        let output = try XCTUnwrap(CGImageDestinationCreateWithURL(url as CFURL, type as CFString, 1, nil))
        CGImageDestinationAddImage(output, try XCTUnwrap(canvas.makeImage()), nil)
        XCTAssertTrue(CGImageDestinationFinalize(output))
        return try XCTUnwrap(FileItem.capture(url))
    }

    func testCentralCropOnlyNominatesPossibleMatch() throws {
        let dir = try fixture()
        let original = try XCTUnwrap(SimilarImages.Fingerprint(image(dir, "first.png")))
        var mirror = Data()
        for i in 0..<256 {
            let start = 4 * (i ^ 15)
            mirror.append(contentsOf: original.pixels[start..<(start+4)])
        }
        let reflected = try XCTUnwrap(SimilarImages.Fingerprint(pixels: mirror, aspect: original.aspect, hash: original.hash))
        XCTAssertTrue(SimilarImages.transformed(original, reflected))
        var crop = Data()
        for i in 0..<256 {
            let x = 2 + (i%16 * 12 + 8)/16
            let y = 2 + (i/16 * 12 + 8)/16
            let start = 4 * (16*y + x)
            crop.append(contentsOf: original.pixels[start..<(start+4)])
        }
        let smaller = try XCTUnwrap(SimilarImages.Fingerprint(pixels: crop, aspect: original.aspect, hash: original.hash))
        XCTAssertTrue(SimilarImages.transformed(original, smaller))
        XCTAssertTrue(SimilarImages.transformed(smaller, original))
        XCTAssertFalse(original.close(to: smaller, radius: 2))
    }

    func testDeepCursorReachesMatchBeyondFirst512Anchors() throws {
        let home = try fixture()
        let candidate = try image(home, "target.png")
        let other = try image(home, "other.png", red: true)
        let target = try JSONEncoder().encode(XCTUnwrap(SimilarImages.Sample(candidate)))
        let unrelated = try JSONEncoder().encode(XCTUnwrap(SimilarImages.Sample(other)))
        let db = try ReviewDatabase(path: home.appending(path: "crowded.sqlite").path)
        try db.run("""
            CREATE TABLE entries(path TEXT PRIMARY KEY,seen INTEGER,failed INTEGER,digest BLOB);
            CREATE TABLE visual(path TEXT PRIMARY KEY,sample BLOB,screen INTEGER);
            CREATE TABLE deepanchors(path TEXT PRIMARY KEY,screen INTEGER);
            INSERT INTO entries VALUES('z',1,0,NULL);
            WITH RECURSIVE ids(n) AS (SELECT 1 UNION ALL SELECT n+1 FROM ids WHERE n<513)
            INSERT INTO deepanchors SELECT printf('%04d',n),0 FROM ids;
            """)
        try db.rows("INSERT INTO visual SELECT path,?,0 FROM deepanchors", [.blob(unrelated)])
        try db.rows("UPDATE visual SET sample=? WHERE path='0513'", [.blob(target)])
        try db.rows("INSERT INTO visual VALUES('z',?,0)", [.blob(target)])
        var cursor = SimilarImages.DeepCursor()
        for number in 1...2 {
            try SimilarImages.deepen(db, cursor: &cursor, budget: 256)
            XCTAssertEqual(cursor.comparisons, number * 256)
            cursor = try JSONDecoder().decode(SimilarImages.DeepCursor.self, from: JSONEncoder().encode(cursor))
        }
        try SimilarImages.deepen(db, cursor: &cursor, budget: 256)
        XCTAssertEqual(cursor.comparisons, 513)
        var group: Data?
        try db.rows("SELECT digest FROM entries") { group = $0.data(0); return false }
        XCTAssertEqual(group, Data("0513".utf8))
    }

    func testDeepResumeClassifiesRotationsAndRetainsReference() throws {
        let home = try fixture(), root = home.appending(path: "Pictures", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: home.appending(path: "Library/Application Support"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let original = try image(root, "a.png")
        let copy = root.appending(path: "b.png")
        try FileManager.default.copyItem(at: original.url, to: copy)
        let rotated = try image(root, "c.png", turn: true)
        _ = try image(root, "d.png", red: true)
        let scanner = Scanner(home: home)
        _ = try scanner.scanDuplicates(root, action: .resume, similar: true) { _,_ in }
        let partial = try XCTUnwrap(scanner.duplicatePass(root, action: .deepen, similar: true, limit: 1))
        XCTAssertFalse(try XCTUnwrap(partial.duplicateIndex).complete)
        XCTAssertTrue(partial.groups.isEmpty)
        let fresh = Scanner(home: home)
        let result = try XCTUnwrap(fresh.scanDuplicates(root, action: .resume, similar: true, limit: 1) { _,_ in })
        XCTAssertGreaterThan(result.duplicateIndex?.deepComparisons ?? 0, 1)
        XCTAssertEqual(result.imageConfidence[copy], .exact)
        XCTAssertEqual(result.imageConfidence[rotated.url], .possible)
        XCTAssertEqual(result.groups.first?.splitKeeper, original.url)
        XCTAssertNil(TrashPlan(report: result, selection: [rotated.url]))
        XCTAssertThrowsError(try DuplicateDraft(report: result, selected: [rotated.url]))
        let draft = try DuplicateDraft(report: result, selected: [copy])
        XCTAssertEqual(try draft.review(result, scanner: fresh).keepers[copy]?.url, original.url)
        try Data("changed".utf8).write(to: original.url)
        XCTAssertThrowsError(try draft.review(result, scanner: fresh))
    }

    func testCrossPageImageDraftAndHiddenKeeperChecks() throws {
        let home = try fixture()
        let root = home.appending(path: "Pictures", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: home.appending(path: "Library/Application Support"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        for n in 0..<9 {
            for suffix in ["a", "b"] {
                _ = try image(root, "\(n)-\(suffix).png", variant: n)
            }
        }
        let scanner = Scanner(home: home)
        let first = try XCTUnwrap(scanner.scanDuplicates(root, action: .resume, similar: true, limit: 3) { _,_ in })
        XCTAssertEqual(first.duplicateIndex?.pages, 2)
        let marks = Set(first.groups.compactMap { $0.files.last?.url })
        let prior = try DuplicateDraft(report: first, selected: marks)
        let next = try XCTUnwrap(scanner.duplicatePass(root, action: .page(1), similar: true))
        let selected = marks.union(next.groups.compactMap { $0.files.last?.url })
        let draft = try DuplicateDraft(report: next, selected: selected, prior: prior)
        XCTAssertEqual(try draft.review(next, scanner: scanner).files.count, 9)
        let keeper = try XCTUnwrap(first.groups.first?.files.first)
        try Data("changed".utf8).write(to: keeper.url)
        XCTAssertThrowsError(try draft.review(next, scanner: scanner))
    }

    func testSavedVisualScanRestoresFilteredMarksAndRechecksKeeper() throws {
        let home = try fixture()
        let root = home.appending(path: "Pictures", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: home.appending(path: "Library/Application Support"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let first = try image(root, "a.png")
        let jpeg = try image(root, "b.jpg", width: 160)
        _ = try image(root, "Screenshot-a.png")
        _ = try image(root, "Screenshot-b.png")
        _ = try image(root, "flat.png", flat: true)
        let scanner = Scanner(home: home)
        func scan(_ action: DuplicateIndex.Action, _ query: DuplicateIndex.Query = .init()) throws -> Report {
            try XCTUnwrap(scanner.scanDuplicates(root, action: action, query: query, similar: true, limit: 1) { _,_ in })
        }
        let partial = try scanner.duplicatePass(root, action: .resume, similar: true, limit: 1)
        XCTAssertEqual(partial?.duplicateIndex?.complete, false)
        let all = try scan(.resume)
        XCTAssertEqual(all.photoGroups.count, 2)
        XCTAssertEqual(all.duplicateIndex?.checked, 4)
        XCTAssertGreaterThanOrEqual(all.skipped, 1)
        var query = DuplicateIndex.Query()
        query.order = .copies
        query.text = "b.jpg"
        query.filter = .photos
        let page = try scan(.page(0), query)
        XCTAssertEqual(page.groups.count, 1)
        let draft = try DuplicateDraft(report: page, selected: [jpeg.url])
        _ = try scan(.save(draft), query)
        let compatible = try scan(.refresh)
        XCTAssertEqual(compatible.duplicateIndex?.savedCount, 1)
        let reopened = try scan(.restore)
        XCTAssertEqual(reopened.duplicateIndex?.restored?.count, 1)
        XCTAssertEqual(reopened.duplicateIndex?.query.order, .copies)
        var changedOrder = reopened
        let earlier = try image(home, "0.png")
        changedOrder.groups = [Group(kind: .similar, title: "Updated", files: [earlier, first, jpeg])]
        let renewed = try DuplicateDraft(report: changedOrder, selected: [jpeg.url], prior: reopened.duplicateIndex?.restored)
        XCTAssertEqual(try renewed.review(changedOrder, scanner: scanner).keepers[jpeg.url]?.url, first.url)
        XCTAssertTrue(try draft.review(reopened, scanner: scanner).comparesImages)
        query.text = ""
        query.filter = .screenshots
        XCTAssertEqual(try scan(.page(0), query).groups.count, 1)
        try Data("changed".utf8).write(to: first.url)
        XCTAssertThrowsError(try draft.review(reopened, scanner: scanner))
        let refreshed = try scan(.refresh)
        XCTAssertEqual(refreshed.duplicateIndex?.reused, 3)
        XCTAssertFalse(try XCTUnwrap(refreshed.duplicateIndex).hasDraft)
        XCTAssertNil(try scanner.duplicatePass(root, action: .resume, similar: true, now: Date().addingTimeInterval(604801)))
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

    func testSuggestionsSeparateScreenshotsPreserveChoicesAndMatchTrashPlan() throws {
        let home = try fixture()
        let dir = home.appending(path: "Pictures", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        for name in ["Original", "Screenshot 1", "Small", "Screen Shot 2"] {
            let file = try image(dir, name + ".png", width: name == "Original" || name == "Screenshot 1" ? 320 : 128)
            try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: name == "Small" ? 1_700_000_000 : 1_600_000_000)], ofItemAtPath: file.url.path)
        }
        let report = try CoveCore.Scanner(home: home).scan(.similar(dir))
        let groups = report.photoGroups
        XCTAssertEqual(groups.count, 2)
        XCTAssertTrue(groups.allSatisfy { Set($0.map(\.quality.screenshot)).count == 1 })
        let images = try XCTUnwrap(groups.first { $0.first?.quality.screenshot == false })
        let original = try XCTUnwrap(PhotoPreference.balanced.keeper(in: images))
        XCTAssertEqual(original.name, "Original.png")
        XCTAssertEqual(PhotoPreference.oldest.keeper(in: images)?.id, original.id)
        XCTAssertEqual(PhotoPreference.newest.keeper(in: images)?.name, "Small.png")
        let extras = PhotoPreference.resolution.extras(in: groups, keeping: [])
        XCTAssertEqual(Set(extras.map(\.name)), ["Small.png", "Screen Shot 2.png"])
        let plan = try XCTUnwrap(TrashPlan(report: report, selection: Set(extras.compactMap(\.file?.url))))
        XCTAssertEqual(plan.bytes, CleanupOutcome.total(extras.map(\.size)))
        let kept = PhotoPreference.balanced.extras(in: groups, keeping: [original.id])
        XCTAssertEqual(kept.map(\.name), ["Screen Shot 2.png"])
        let filtered = report.excluding(IgnoreList(paths: [try XCTUnwrap(original.file).url.path]))
        XCTAssertEqual(filtered.photoGroups.count, 1)
        XCTAssertTrue(filtered.photoGroups.first?.first?.quality.screenshot == true)
    }

    func testSharpnessUsesEdgesAndBulkSelectionProtectsLibraryAssets() throws {
        let dir = try fixture()
        func choice(_ name: String, flat: Bool, locked: Bool = false) throws -> PhotoCandidate {
            let file = try image(dir, name + ".png", flat: flat)
            let preview = try XCTUnwrap(SimilarImages.preview(file, maxPixelSize: 128))
            let quality = PhotoQuality(preview.image, width: 320, height: 160, screenshot: false)
            return PhotoCandidate(asset: .init(id: name, name: name, width: 320, height: 160,
                                               protection: locked ? "Favorite" : nil), quality: quality)
        }
        let blurred = try choice("soft", flat: true)
        let sharp = try choice("sharp", flat: false)
        let favorite = try choice("favorite", flat: true, locked: true)
        let group = [blurred, favorite, sharp]
        XCTAssertGreaterThan(sharp.quality.detail, blurred.quality.detail)
        XCTAssertEqual(PhotoPreference.sharpest.keeper(in: group)?.id, sharp.id)
        XCTAssertEqual(PhotoPreference.balanced.extras(in: [group], keeping: []).map(\.id), [blurred.id])
        XCTAssertTrue(PhotoPreference.oldest.extras(in: [group], keeping: []).isEmpty)
        XCTAssertTrue(PhotoPreference.sharpest.extras(in: [group], keeping: [sharp.id]).isEmpty)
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
