import Foundation
import XCTest
@testable import CoveCore

final class PublisherDiskImageFeedTests: XCTestCase {
    // Public full-release enclosure metadata from https://rectangleapp.com/downloads/updates.xml
    // and https://www.iina.io/appcast.xml. No installer binaries are used or fetched.
    private let rectangle = """
    <item>
      <sparkle:version>114</sparkle:version>
      <sparkle:shortVersionString>2.0.7</sparkle:shortVersionString>
      <sparkle:minimumSystemVersion>14.0</sparkle:minimumSystemVersion>
      <enclosure url="https://download.rectangleapp.com/Rectangle2.0.7.dmg" length="5452788" type="application/octet-stream"
        sparkle:edSignature="/YDgD7l2GCsdZh1mxNM93ZP2oAv95En6BqSdsQvtdod534jkR1PEVVYNcBezSYjy3pMdX438sDVNzogRYe6IAQ=="/>
      <sparkle:deltas><enclosure url="https://download.rectangleapp.com/Rectangle114-113.delta" sparkle:deltaFrom="113"/></sparkle:deltas>
    </item>
    """
    private let iina = """
    <item>
      <sparkle:version>184</sparkle:version>
      <sparkle:shortVersionString>1.5.2</sparkle:shortVersionString>
      <sparkle:minimumSystemVersion>12</sparkle:minimumSystemVersion>
      <enclosure url="https://dl-portal.iina.io/IINA.v1.5.2.dmg" length="112444318" type="application/octet-stream"
        sparkle:edSignature="YvN/vxQqiuou4ez/z4B3iIMOpVyHeteFn3CJ1iLc0fLJTtT6VOeYjYIwvI1N6SDVRj460ZBBH4sPGYAuHdbKBQ=="
        sparkle:dsaSignature="MCwCFAxL+v2/VT4p+O85eBFFH+LYua/SAhQ7gWVh173wyKI/tmGzR1612vIcRQ=="/>
      <sparkle:releaseNotesLink xml:lang="en">https://www.iina.io/release-note/1.5.2.html</sparkle:releaseNotesLink>
    </item>
    """

    private func release(_ items: String, _ signer: PublisherPackage.Signer) -> AppRelease? {
        let xml = """
        <rss xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle" version="2.0">
          <channel>\(items)</channel>
        </rss>
        """
        return AppRelease.publisherRelease(Data(xml.utf8), id: signer.bundleID)
    }

    func testStableDiskImageOffersUseOnlyPinnedPublisherURLs() throws {
        let offers: [(String, PublisherPackage.Signer, String, Int64, String, String, String)] = [
            (rectangle, PublisherPackage.rectangle, "https://download.rectangleapp.com/Rectangle2.0.7.dmg", 5_452_788, "2.0.7", "114", "14.0"),
            (iina, PublisherPackage.iina, "https://dl.iina.io/IINA.v1.5.2.dmg", 112_444_318, "1.5.2", "184", "12")
        ]
        for (item, signer, url, length, version, build, minimum) in offers {
            let listing = try XCTUnwrap(release(item, signer))
            let package = try XCTUnwrap(listing.package)
            XCTAssertTrue(PublisherPackage.supported.contains(signer))
            XCTAssertEqual(package.signer, signer)
            XCTAssertEqual(Data(base64Encoded: signer.key)?.count, 32)
            XCTAssertEqual(package.url.absoluteString, url)
            XCTAssertTrue(package.isDiskImage)
            XCTAssertNil(package.assetRepository)
            XCTAssertEqual(package.bytes, length)
            XCTAssertEqual(package.signature.count, 64)
            XCTAssertFalse(package.authentic(Data("fixture".utf8)))
            XCTAssertNil(listing.publisherUpgrade)
            var plist = ["CFBundleVersion": build, "CFBundleShortVersionString": version, "LSMinimumSystemVersion": minimum]
            XCTAssertTrue(package.matchesReplacement(plist))
            for key in plist.keys {
                let original = plist[key]
                plist[key] = "1.0"
                XCTAssertFalse(package.matchesReplacement(plist))
                plist[key] = original
            }
        }
    }

    func testAmbiguousOrUntrustedEnclosuresStayManual() {
        XCTAssertNil(release(rectangle, PublisherPackage.iina)?.package)
        XCTAssertNil(release(iina, PublisherPackage.rectangle)?.package)
        XCTAssertNil(release(iina.replacingOccurrences(of: "dl-portal.", with: "dl."), PublisherPackage.iina)?.package)
        for (item, signer) in [(rectangle, PublisherPackage.rectangle), (iina, PublisherPackage.iina)] {
            XCTAssertNil(release(item + item, signer)?.package)
            for (from, to) in [
                ("https://", "http://"), ("https://", "https://example.org/"), (".dmg", ".DMG"),
                (".dmg", ".dmg?token"), (".dmg", ".zip"), ("type=\"application/octet-stream\"", "type=\"application/zip\""),
                ("length=\"", "length=\"999999"), ("sparkle:edSignature", "signature"),
                ("<item>", "<item><sparkle:version>9999</sparkle:version>"),
                ("<item>", "<item><sparkle:phasedRolloutInterval>86400</sparkle:phasedRolloutInterval>"),
                ("<item>", "<item><sparkle:channel>beta</sparkle:channel>"),
                ("<item>", "<item><sparkle:os>windows</sparkle:os>"),
                ("<item>", "<item><sparkle:minimumAutoupdateVersion>999</sparkle:minimumAutoupdateVersion>"),
                ("<item>", "<item><enclosure url=\"https://example.org/extra.dmg\"/>")
            ] {
                XCTAssertNil(release(item.replacingOccurrences(of: from, with: to), signer)?.package, "\(signer.name) \(to)")
            }
        }
    }
}
