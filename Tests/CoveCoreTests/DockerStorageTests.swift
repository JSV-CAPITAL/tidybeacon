import Foundation
import XCTest
@testable import CoveCore

final class DockerStorageTests: XCTestCase {
    private func record(_ id: String, type: String = "regular", active: Bool = false, shared: Bool = false,
                        recent: Bool = false, lastUsed: String = "null") -> String {
        let created = recent ? "2026-05-29T12:00:00Z" : "2026-05-01T08:30:15.123456789Z"
        return """
            {"ID":"\(id)","Size":100,"InUse":\(active),"Shared":\(shared),"Type":"\(type)",
             "CreatedAt":"\(created)","LastUsedAt":\(lastUsed)}
            """
    }

    private func engine(_ socket: Stamp, records: [String], id: String = "local",
                        result: String? = nil) -> DockerStorage {
        DockerStorage(identity: { socket }) { args in
            let path = FileManager.default.homeDirectoryForCurrentUser.appending(path: ".docker/run/docker.sock").path
            XCTAssertEqual(Array(args.prefix(5)), ["--disable", "--noproxy", "*", "--unix-socket", path])
            XCTAssertFalse(args.contains("--retry"))
            let route = try XCTUnwrap(args.last?.removingPercentEncoding)
            switch route {
            case "http://localhost/v1.47/info":
                XCTAssertTrue(args.contains("GET"))
                return Data("""
                    {"ID":"\(id)","OperatingSystem":"Docker Desktop","SystemTime":"2026-06-01T00:00:00Z"}
                    """.utf8)
            case "http://localhost/v1.47/system/df?type=build-cache":
                XCTAssertTrue(args.contains("GET"))
                return Data("{\"BuildCache\":[\(records.joined(separator: ","))]}".utf8)
            case #"http://localhost/v1.47/build/prune?filters={"until":["168h"]}"#:
                XCTAssertTrue(args.contains("POST"))
                return Data(try XCTUnwrap(result, "Unexpected prune request").utf8)
            default:
                XCTFail("Unexpected Docker route")
                return Data()
            }
        }
    }

    func testScopeAgeAndDaemonReclaimedSpace() throws {
        let socket = Stamp(try XCTUnwrap(metadata(try fixture())))
        let rows = [
            record("old"), record("active", active: true), record("shared", shared: true),
            record("internal", type: "internal"), record("frontend", type: "frontend"),
            record("used", lastUsed: "\"2026-05-31T10:00:00+00:00\"")
        ]
        let docker = engine(socket, records: rows, result: #"{"SpaceReclaimed":74}"#)
        let report = try docker.scan()
        XCTAssertEqual(report.total, 600)
        XCTAssertEqual(report.count, 1)
        XCTAssertEqual(report.bytes, 100)
        XCTAssertEqual(try docker.prune(report), 74)
    }

    func testRechecksSocketDaemonAndCacheBeforePrune() throws {
        let socket = Stamp(try XCTUnwrap(metadata(try fixture())))
        let other = Stamp(try XCTUnwrap(metadata(try fixture())))
        let rows = [record("old")]
        let report = try engine(socket, records: rows).scan()
        XCTAssertThrowsError(try engine(other, records: rows).prune(report))
        XCTAssertThrowsError(try engine(socket, records: rows, id: "changed").prune(report))
        XCTAssertThrowsError(try engine(socket, records: [record("other")]).prune(report))
        XCTAssertThrowsError(try engine(socket, records: [record("old", active: true)]).prune(report))
        let empty = engine(socket, records: [])
        XCTAssertThrowsError(try empty.prune(empty.scan()))
    }

    func testRejectsUnknownAgeIncompleteReportsAndUnconfirmedPrune() throws {
        let socket = Stamp(try XCTUnwrap(metadata(try fixture())))
        XCTAssertThrowsError(try engine(socket, records: [record("recent", recent: true)]).scan())
        XCTAssertThrowsError(try engine(socket, records: ["{}"]).scan())
        XCTAssertThrowsError(try engine(socket, records: [record("a"), record("a")]).scan())
        let docker = engine(socket, records: [record("old")], result: "{}")
        XCTAssertThrowsError(try docker.prune(docker.scan())) { error in
            XCTAssertTrue(error.localizedDescription.contains("didn’t confirm"))
        }
    }
}

extension DockerStorageTests {
    func testSocketMustExistAndCannotBeAFileOrLink() throws {
        let root = try fixture()
        let socket = root.appending(path: "docker.sock")
        let engine = DockerStorage(socket: socket)
        XCTAssertThrowsError(try engine.scan())
        try Data().write(to: socket)
        XCTAssertThrowsError(try engine.scan())
        let link = root.appending(path: "link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: socket)
        XCTAssertThrowsError(try DockerStorage(socket: link).scan())
    }
}
