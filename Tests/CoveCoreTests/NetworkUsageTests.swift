import XCTest
@testable import CoveCore

final class NetworkUsageTests: XCTestCase {
    private let start = Date(timeIntervalSinceReferenceDate: 100)

    private func reading(_ down: UInt64, _ up: UInt64, index: Int = 5) -> NetworkUsage.Counters {
        .init(index: index, label: "Wi-Fi · en0", inbound: down, outbound: up)
    }

    func testPhysicalAdaptersOnly() {
        let supported = NetworkUsage.Counters.supported
        XCTAssertTrue(supported("en0", .wifi))
        XCTAssertTrue(supported("en12", .wiredEthernet))
        XCTAssertFalse(supported("en1", .other))
        XCTAssertFalse(supported("en0", .loopback))
        XCTAssertFalse(supported("awdl0", .wifi))
        XCTAssertFalse(supported("utun2", .wiredEthernet))
        XCTAssertFalse(supported("bridge2", .wiredEthernet))
    }

    func testRatesUseElapsedTimeAndOnlyAccumulateMeasuredDeltas() {
        var usage = NetworkUsage()
        let past32Bits = UInt64(UInt32.max)
        usage.sample(reading(past32Bits, 400), connected: true, at: start)
        XCTAssertEqual(usage.state, .sampling)
        XCTAssertNil(usage.download)
        usage.sample(reading(past32Bits + 3000, 450), connected: true, at: start.addingTimeInterval(2.5))
        XCTAssertEqual(usage.state, .active)
        XCTAssertEqual(usage.download, 1200)
        XCTAssertEqual(usage.upload, 20)
        usage.sample(reading(past32Bits + 3000, 470), connected: true, at: start.addingTimeInterval(4.5))
        XCTAssertEqual(usage.download, 0)
        XCTAssertEqual(usage.upload, 10)
        XCTAssertEqual(usage.received, 3000)
        XCTAssertEqual(usage.sent, 70)
    }

    func testResetsSwitchesGapsAndMissingCountersRestartMeasurement() {
        var usage = NetworkUsage()
        func sample(_ counters: NetworkUsage.Counters?, _ time: TimeInterval, connected: Bool = true) {
            usage.sample(counters, connected: connected, at: start.addingTimeInterval(time))
            XCTAssertNil(usage.download)
            XCTAssertNil(usage.upload)
            XCTAssertEqual(usage.received, 0)
            XCTAssertEqual(usage.sent, 0)
        }
        sample(reading(100, 100), 0)
        sample(reading(200, 90), 2)
        sample(reading(300, 100, index: 9), 4)
        sample(reading(400, 200, index: 9), 20)
        sample(reading(500, 300, index: 9), 19)
        sample(nil, 21)
        XCTAssertEqual(usage.state, .unavailable)
        sample(reading(800, 450), 23)
        sample(nil, 25, connected: false)
        XCTAssertEqual(usage.state, .offline)
        sample(reading(1000, 500), 27)
        sample(reading(.max, .max), 29)
        sample(reading(30, 40), 31)
        usage.sample(reading(80, 110), connected: true, at: start.addingTimeInterval(33))
        XCTAssertEqual(usage.download, 25)
        XCTAssertEqual(usage.upload, 35)
    }
}
