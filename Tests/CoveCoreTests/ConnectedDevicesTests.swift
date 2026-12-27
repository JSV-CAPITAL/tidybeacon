import XCTest
@testable import CoveCore

final class ConnectedDevicesTests: XCTestCase {
    private func drive(_ path: String = "/Volumes/Backup", local: Bool? = true,
                       internalBus: Bool? = false, readOnly: Bool = false,
                       mountID: UInt64 = 42, mediaID: UInt64? = 77, volumeID: String? = "A",
                       total: Int64? = 100_000_000_000, free: Int64? = 8_000_000_000,
                       home: String = "/Users/Test") -> ConnectedDrive? {
        ConnectedDrive(url: URL(filePath: path, directoryHint: .isDirectory), local: local,
                       internalBus: internalBus, readOnly: readOnly, mountID: mountID, mediaID: mediaID,
                       volumeID: volumeID, total: total, available: free, home: URL(filePath: home))
    }

    func testOnlyKnownLocalExternalRootsQualify() throws {
        for path in ["/", "/Users/Test", "/Volumes", "/Volumes/Backup/Nested", "/Volumes/Bad\nName"] {
            XCTAssertNil(drive(path))
        }
        XCTAssertNil(drive(local: false))
        XCTAssertNil(drive(local: nil))
        XCTAssertNil(drive(internalBus: true))
        XCTAssertNil(drive(internalBus: nil))
        XCTAssertFalse(try XCTUnwrap(drive(home: "/Volumes/Backup/User")).canEject)
        XCTAssertTrue(try XCTUnwrap(drive(home: "/Volumes/BackupTwo/User")).canEject)
        let unknown = try XCTUnwrap(drive(mediaID: nil, volumeID: nil))
        XCTAssertFalse(unknown.identifiable)
        XCTAssertFalse(unknown.matches(unknown))
        XCTAssertFalse(unknown.canEject)
        XCTAssertFalse(try XCTUnwrap(drive(mediaID: nil)).canEject)
    }

    func testRechecksIdentityAfterDisconnectOrReuseWithoutDependingOnFreeSpace() throws {
        let seen = try XCTUnwrap(drive())
        XCTAssertTrue(seen.matches(drive(free: 0)))
        XCTAssertFalse(seen.matches(nil))
        XCTAssertFalse(seen.matches(drive("/Volumes/Other")))
        XCTAssertFalse(seen.matches(drive(mountID: 43)))
        XCTAssertFalse(seen.matches(drive(mediaID: 76)))
        XCTAssertFalse(seen.matches(drive(volumeID: "B")))
        XCTAssertFalse(seen.matches(drive(readOnly: true)))
    }

    func testSpaceAlertNeedsBothThresholdsAndValidWritableCapacity() throws {
        XCTAssertTrue(try XCTUnwrap(drive()).lowSpace)
        XCTAssertTrue(try XCTUnwrap(drive(free: 0)).lowSpace)
        XCTAssertFalse(try XCTUnwrap(drive(readOnly: true)).lowSpace)
        XCTAssertFalse(try XCTUnwrap(drive(free: 10_000_000_000)).lowSpace)
        XCTAssertFalse(try XCTUnwrap(drive(total: 500_000_000_000, free: 20_000_000_000)).lowSpace)
        for invalid in [drive(total: 0), drive(total: 1), drive(free: nil), drive(free: -1), drive(total: nil)] {
            let item = try XCTUnwrap(invalid)
            XCTAssertNil(item.available)
            XCTAssertFalse(item.lowSpace)
        }
    }

    func testBusyAndUnconfirmedEjectErrorsStaySeparate() {
        let errors = [NSError(domain: NSCocoaErrorDomain, code: CocoaError.Code.fileManagerUnmountBusy.rawValue),
                      NSError(domain: NSPOSIXErrorDomain, code: Int(EBUSY)),
                      NSError(domain: NSCocoaErrorDomain, code: 0,
                              userInfo: [NSFileManagerUnmountDissentingProcessIdentifierErrorKey: 123])]
        for error in errors {
            XCTAssertEqual(ConnectedDrive.EjectError.classify(error), .busy)
        }
        XCTAssertEqual(ConnectedDrive.EjectError.classify(NSError(domain: "unknown", code: 0)), .failed)
    }

    func testUnknownAccessoryBatteryNeverGeneratesLowBatteryWarning() throws {
        func accessory(_ percent: NSNumber?, transport: String = "Bluetooth", builtIn: Bool = false,
                       name: String = "Mouse") -> ConnectedAccessory? {
            ConnectedAccessory(id: 42, name: name, transport: transport, builtIn: builtIn, percent: percent)
        }
        XCTAssertNil(accessory(0, builtIn: true))
        XCTAssertNil(accessory(1, transport: "Virtual"))
        XCTAssertNil(accessory(1, name: "\n"))
        let invalid: [NSNumber?] = [nil, -1, 101, 3.9, NSNumber(value: true)]
        for value in invalid {
            let device = try XCTUnwrap(accessory(value))
            XCTAssertNil(device.percent)
            XCTAssertFalse(device.lowBattery)
        }
        XCTAssertTrue(try XCTUnwrap(accessory(20, transport: "Bluetooth Low Energy")).lowBattery)
        XCTAssertTrue(try XCTUnwrap(accessory(0)).lowBattery)
        XCTAssertFalse(try XCTUnwrap(accessory(21, transport: "USB")).lowBattery)
    }

    func testCompositeInputsPreferBatteryReadingAndKeepNamesakesSeparate() throws {
        func input(_ id: UInt64, battery: NSNumber? = nil) throws -> ConnectedAccessory {
            try XCTUnwrap(ConnectedAccessory(id: id, name: "Keys", transport: "USB", builtIn: false, percent: battery))
        }
        let devices = try ConnectedAccessory.grouped([(input(1), 100), (input(2, battery: 17), 100),
                                                      (input(3), 200), (input(4), 0), (input(5), nil)])
        XCTAssertEqual(devices.map(\.id), [2, 3, 4, 5])
        XCTAssertEqual(devices.first?.percent, 17)
    }
}
