import XCTest
@testable import CoveCore

final class DiskDiagnosticsTests: XCTestCase {
    private typealias Record = [String: Any]

    private struct Fixture {
        var info: Record = ["APFSContainerReference": "disk3", "DeviceIdentifier": "disk3s1",
                            "FreeSpace": 0, "VolumeSize": 0, "SMARTStatus": "Verified"]
        var volumes: [Record] = [
            ["DeviceIdentifier": "disk3s2", "Roles": ["System"], "Name": "System", "CapacityInUse": 100],
            ["DeviceIdentifier": "disk3s1", "Roles": ["Data"], "Name": "Data", "CapacityInUse": 500]
        ]
        var current: Record = ["ContainerReference": "disk3", "CapacityFree": 300, "CapacityCeiling": 1000,
                               "PhysicalStores": [["DeviceIdentifier": "disk0s2"]]]
        var data: Record? = ["Snapshots": []]
        var system: Record? = ["Snapshots": [["SnapshotName": "com.apple.os.update-A", "Purgeable": false]]]
        var physical: Record? = ["DeviceIdentifier": "disk0s2", "SMARTStatus": "Verified"]
        var whole: Record?

        func read(available: Int64 = 420, allocationOnly: Bool = false) throws -> DiskDiagnostics {
            try DiskDiagnostics.read(available: available, allocationOnly: allocationOnly) { args in
                if allocationOnly && args.last != "/System/Volumes/Data" && args.last != "disk3" {
                    XCTFail("Volume sampling must skip physical drive and snapshot queries")
                }
                let answer: Record?
                switch args {
                case ["info", "-plist", "/System/Volumes/Data"]: answer = info
                case ["apfs", "list", "-plist", "disk3"]:
                    var container = current
                    container["Volumes"] = volumes
                    answer = ["Containers": [["ContainerReference": "disk8"], container]]
                case ["info", "-plist", "disk0s2"]: answer = physical
                case ["info", "-plist", "disk0"]: answer = whole
                case ["apfs", "listSnapshots", "-plist", "disk3s1"]: answer = data
                case ["apfs", "listSnapshots", "-plist", "/"]: answer = system
                default: XCTFail("Unexpected query \(args)"); return nil
                }
                guard let answer else { return nil }
                return try PropertyListSerialization.data(fromPropertyList: answer, format: .xml, options: 0)
            }
        }
    }

    func testContainerCapacityUsesSharingAndKeepsAvailabilitySeparate() throws {
        let disk = try Fixture().read()
        XCTAssertEqual(DiskDiagnostics.Allocation(disk, identity: UUID())?.dataSnapshotCount, 0)
        XCTAssertNil(try DiskDiagnostics.Allocation(Fixture().read(allocationOnly: true), identity: UUID())?.dataSnapshotCount)
        XCTAssertEqual(disk.capacity, 1000)
        XCTAssertEqual(disk.free, 300)
        XCTAssertEqual(disk.allocated, 700)
        XCTAssertEqual(disk.available, 420)
        XCTAssertEqual(disk.volumes.map(\.id), ["disk3s1", "disk3s2"])
        XCTAssertEqual(disk.unattributed, 100)
        XCTAssertEqual(disk.stores.first?.status, .verified)
        XCTAssertNil(try Fixture().read(available: 1001).available)
    }

    func testMissingOverlappingAndOverflowingVolumeCountsDoNotProduceAFabricatedRemainder() throws {
        var fixture = Fixture()
        for amount in [nil, -1, 500, Int64.max] as [Int64?] {
            fixture.volumes[0]["CapacityInUse"] = amount
            XCTAssertNil(try fixture.read().unattributed)
        }
    }

    func testNoSnapshotIsDifferentFromUnavailableOrIncompleteInventory() throws {
        var fixture = Fixture()
        let first = try fixture.read()
        XCTAssertEqual(first.dataSnapshots?.count, 0)
        XCTAssertEqual(first.systemSnapshots?.first?.timeMachine, false)
        XCTAssertEqual(first.systemSnapshots?.first?.purgeable, false)
        fixture.data = ["Snapshots": [["SnapshotName": "com.apple.TimeMachine.2026-01-01-123456.local",
                                        "Purgeable": true]]]
        fixture.system = nil
        let second = try fixture.read()
        XCTAssertEqual(second.dataSnapshots?.first?.timeMachine, true)
        XCTAssertEqual(second.dataSnapshots?.first?.purgeable, true)
        XCTAssertNil(second.systemSnapshots)
        fixture.data = ["Snapshots": [["XID": 100]]]
        XCTAssertNil(try fixture.read().dataSnapshots)
    }

    func testSMARTFailureOrAbsenceCannotInheritVerifiedFromTheLogicalVolume() throws {
        var fixture = Fixture()
        fixture.physical = ["DeviceIdentifier": "disk0s2", "SMARTStatus": "Failing"]
        XCTAssertEqual(try fixture.read().stores.first?.status, .failing)
        fixture.physical = ["DeviceIdentifier": "disk0s2", "SMARTStatus": "Not Supported"]
        XCTAssertEqual(try fixture.read().stores.first?.status, .unsupported)
        fixture.physical = ["DeviceIdentifier": "disk0s2", "ParentWholeDisk": "disk0"]
        fixture.whole = ["DeviceIdentifier": "disk0", "SMARTStatus": "Verified"]
        XCTAssertEqual(try fixture.read().stores.first?.status, .verified)
        fixture.whole = ["DeviceIdentifier": "disk1", "SMARTStatus": "Verified"]
        XCTAssertEqual(try fixture.read().stores.first?.status, .unknown)
        fixture.physical = nil
        XCTAssertEqual(try fixture.read().stores.first?.status, .unknown)
    }

    func testAllocationGroupsReconcileAndRejectDifferentOrIncompleteVolumes() throws {
        let id = UUID()
        var fixture = Fixture()
        let before = try XCTUnwrap(DiskDiagnostics.Allocation(fixture.read(allocationOnly: true), identity: id))
        fixture.current["CapacityFree"] = 230
        fixture.volumes[1]["CapacityInUse"] = 470
        fixture.volumes.append(["DeviceIdentifier": "disk3s4", "CapacityInUse": 45, "Roles": ["VM"]])
        fixture.volumes.append(["DeviceIdentifier": "disk3s5", "CapacityInUse": 20, "Roles": ["Update"]])
        fixture.volumes.append(["DeviceIdentifier": "disk3s6", "CapacityInUse": 10, "Roles": []])
        let snapshot = try fixture.read(allocationOnly: true)
        let after = try XCTUnwrap(DiskDiagnostics.Allocation(snapshot, identity: id))
        let changes = try XCTUnwrap(after.changes(from: before))
        XCTAssertEqual(changes, [.data: -30, .system: 20, .vm: 45, .other: 10, .overhead: 25])
        XCTAssertEqual(changes.values.reduce(0, +), after.allocated - before.allocated)
        XCTAssertNil(DiskDiagnostics.Allocation(snapshot, identity: UUID())?.changes(from: before))
        XCTAssertNil(before.changes(from: after))
        fixture.current["CapacityCeiling"] = 1200
        XCTAssertNil(try DiskDiagnostics.Allocation(fixture.read(), identity: id)?.changes(from: before))
        fixture.volumes[0]["CapacityInUse"] = nil
        XCTAssertNil(try DiskDiagnostics.Allocation(fixture.read(), identity: id))
    }

    func testInvalidContainerOrDeviceIdentityDoesNotIssueFollowUpCommands() throws {
        var fixture = Fixture()
        fixture.info["APFSContainerReference"] = "-all"
        XCTAssertThrowsError(try fixture.read())
        fixture = Fixture()
        fixture.volumes.append(fixture.volumes[0])
        XCTAssertThrowsError(try fixture.read())
        fixture = Fixture()
        fixture.info["DeviceIdentifier"] = "disk3s6"
        XCTAssertThrowsError(try fixture.read())
        fixture = Fixture()
        fixture.current["CapacityFree"] = 1001
        XCTAssertThrowsError(try fixture.read())
        fixture = Fixture()
        fixture.current["PhysicalStores"] = [["DeviceIdentifier": "/Volumes/Not a device"]]
        XCTAssertTrue(try fixture.read().stores.isEmpty)
        XCTAssertThrowsError(try DiskDiagnostics.read(available: nil) { _ in Data("broken".utf8) })
    }
}
