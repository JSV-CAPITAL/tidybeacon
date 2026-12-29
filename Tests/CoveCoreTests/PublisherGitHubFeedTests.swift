import Foundation
import XCTest
@testable import CoveCore

final class PublisherGitHubFeedTests: XCTestCase {
    func testFixedFeedPackagesAndReleaseAssetHandoffs() throws {
        let samples: [(PublisherPackage.Signer, String, String, String, String, String)] = [
            (PublisherPackage.monitorControl, "4.4.0", "7152", "10.14", "103784142",
             "https://github.com/MonitorControl/MonitorControl/releases/download/v4.4.0/MonitorControl.4.4.0.dmg"),
            (PublisherPackage.repoBar, "0.13.2", "45", "15.0", "1102879031",
             "https://github.com/steipete/RepoBar/releases/download/v0.13.2/RepoBar-0.13.2.zip"),
            (PublisherPackage.trimmy, "0.12.1", "42", "15.0", "1097298513",
             "https://github.com/steipete/Trimmy/releases/download/v0.12.1/Trimmy-0.12.1.zip")
        ]
        let signature = Data(repeating: 23, count: 64).base64EncodedString()
        let arm = "<sparkle:hardwareRequirements>arm64</sparkle:hardwareRequirements>"
        for (signer, version, build, minimum, repository, address) in samples {
            let xml = """
            <rss xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle"><channel><item>
            <sparkle:version>\(build)</sparkle:version>
            <sparkle:shortVersionString>\(version)</sparkle:shortVersionString>
            <sparkle:minimumSystemVersion>\(minimum)</sparkle:minimumSystemVersion>
            \(signer == PublisherPackage.trimmy ? arm : "")
            <enclosure url="\(address)" length="12" type="application/octet-stream" sparkle:edSignature="\(signature)"/>
            </item></channel></rss>
            """
            func parse(_ text: String) -> AppRelease? {
                AppRelease.publisherRelease(Data(text.utf8), id: signer.bundleID)
            }
            let release = try XCTUnwrap(parse(xml))
            XCTAssertTrue(PublisherPackage.supported.contains(signer))
            XCTAssertEqual(Data(base64Encoded: signer.key)?.count, 32)
            XCTAssertNil(release.publisherUpgrade)
            if signer == PublisherPackage.trimmy {
                XCTAssertNil(parse(xml.replacingOccurrences(of: arm, with: ""))?.package)
                XCTAssertNil(parse(xml.replacingOccurrences(of: "arm64", with: "x86_64"))?.package)
                #if !arch(arm64)
                XCTAssertNil(release.package)
                XCTAssertTrue(release.publisherBlock?.contains("Apple silicon") == true)
                continue
                #endif
            }
            let package = try XCTUnwrap(release.package)
            XCTAssertEqual(package.signer, signer)
            XCTAssertEqual(package.isDiskImage, signer == PublisherPackage.monitorControl)
            XCTAssertEqual(package.url.absoluteString, address)
            XCTAssertFalse(package.authentic(Data(repeating: 0, count: 12)))
            let asset = "https://release-assets.githubusercontent.com/github-production-release-asset/\(repository)/\(UUID().uuidString.lowercased())?proof=fixture"
            XCTAssertEqual(package.assetURL(asset)?.absoluteString, asset)
            XCTAssertNil(package.assetURL(asset.replacingOccurrences(of: repository, with: "1097695258")))
            var plist = ["CFBundleVersion": build, "CFBundleShortVersionString": version, "LSMinimumSystemVersion": minimum]
            XCTAssertEqual(package.matchesReplacement(plist), AppRelease.supportsSystem(minimum))
            plist["LSMinimumSystemVersion"] = "10.0"
            XCTAssertFalse(package.matchesReplacement(plist))
            for (from, to) in [("github.com", "example.org"), ("/v\(version)/", "/v0.0.1/"),
                               ("<item>", "<item>\(arm)"), ("<item>", "<item><sparkle:channel>beta</sparkle:channel>"),
                               ("<item>", "<item><sparkle:phasedRolloutInterval>12</sparkle:phasedRolloutInterval>"),
                               ("application/octet-stream", "text/plain"), ("length=\"12\"", ""), (signature, "invalid")] {
                XCTAssertNil(parse(xml.replacingOccurrences(of: from, with: to))?.package, "\(signer.name) \(to)")
            }
        }
    }
}
