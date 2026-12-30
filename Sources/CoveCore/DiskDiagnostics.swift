import Darwin
import Foundation

/// A read-only point-in-time inventory of the startup APFS container.
public struct DiskDiagnostics: Sendable {
    public struct Volume: Identifiable, Sendable {
        public let id: String
        public let name: String
        public let roles: [String]
        public let allocated: Int64?
    }

    public struct Store: Identifiable, Sendable {
        public enum Status: String, Sendable {
            case verified = "Verified"
            case failing = "Failing"
            case unsupported = "Not supported"
            case unknown = "Unavailable"
        }
        public let id: String
        public let status: Status
    }

    public struct Snapshot: Identifiable, Sendable {
        public let id: String
        public let purgeable: Bool?
        public var timeMachine: Bool { id.hasPrefix("com.apple.TimeMachine.") }
    }

    public let date = Date()
    public let container: String
    public let capacity: Int64
    public let free: Int64
    public let available: Int64?
    public let volumes: [Volume]
    public let stores: [Store]
    public let dataSnapshots: [Snapshot]?
    public let systemSnapshots: [Snapshot]?
    public var allocated: Int64 { capacity - free }
    public var unattributed: Int64? {
        guard let total = CleanupOutcome.total(volumes.map(\.allocated)), total <= allocated else { return nil }
        return allocated - total
    }

    private enum Failure: LocalizedError {
        case unavailable
        var errorDescription: String? {
            "The startup APFS container couldn’t be verified. Try again or check the startup disk in Disk Utility."
        }
    }

    private static let dataPath = "/System/Volumes/Data"

    public static func read() throws -> Self {
        let deadline = ContinuousClock.now + .seconds(15)
        let values = try? URL(filePath: dataPath).resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        return try read(available: values?.volumeAvailableCapacityForImportantUsage) {
            try diskutil($0, deadline: deadline)
        }
    }

    /// Disjoint groups. Folder and process readings are separate and must never be added to these.
    public struct Allocation: Sendable {
        public enum Group: String, CaseIterable, Sendable {
            case data = "Data volumes"
            case vm = "Virtual memory"
            case system = "System & updates"
            case other = "Other volumes"
            case overhead = "Outside volume totals"
        }

        public let date: Date
        public let allocated: Int64
        public let dataSnapshotCount: Int?
        private let identity: UUID
        private let capacity: Int64
        private var groups: [Group: Int64] = [:]

        init?(_ disk: DiskDiagnostics, identity: UUID) {
            guard let rest = disk.unattributed else { return nil }
            self.identity = identity
            date = disk.date
            capacity = disk.capacity
            dataSnapshotCount = disk.dataSnapshots?.count
            allocated = disk.allocated
            groups[.overhead] = rest
            for volume in disk.volumes {
                guard let bytes = volume.allocated else { return nil }
                let group: Group
                if volume.roles.contains("VM") { group = .vm }
                else if volume.roles.contains("Data") { group = .data }
                else if !Set(volume.roles).isDisjoint(with: ["System", "Update", "Preboot", "Recovery"]) {
                    group = .system
                } else { group = .other }
                groups[group, default: 0] += bytes
            }
        }

        public func changes(from prior: Self) -> [Group: Int64]? {
            guard identity == prior.identity, capacity == prior.capacity, date > prior.date else { return nil }
            return Dictionary(uniqueKeysWithValues: Group.allCases.map {
                ($0, groups[$0, default: 0] - prior.groups[$0, default: 0])
            })
        }
    }

    public static func allocation(home: URL, countSnapshots: Bool = false) throws -> Allocation? {
        func identity(_ url: URL) -> UUID? {
            guard let value = try? url.resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString else { return nil }
            return UUID(uuidString: value)
        }
        guard let id = identity(URL(filePath: dataPath)), identity(home) == id else { return nil }
        let deadline = ContinuousClock.now + .seconds(8)
        let disk = try read(available: nil, allocationOnly: true, countSnapshots: countSnapshots) { try diskutil($0, deadline: deadline) }
        return Allocation(disk, identity: id)
    }

    static func read(available: Int64?, allocationOnly: Bool = false, countSnapshots: Bool = false, query: ([String]) throws -> Data?) throws -> Self {
        typealias Record = [String: Any]
        func plist(_ args: [String]) throws -> Record? {
            try Task.checkCancellation()
            guard let data = try query(args) else { return nil }
            return (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? Record
        }
        func device(_ value: Any?) -> String? {
            guard let id = value as? String, id.wholeMatch(of: /disk[0-9]{1,8}(s[0-9]{1,8}){0,2}/) != nil else { return nil }
            return id
        }
        func size(_ value: Any?) -> Int64? {
            guard let n = value as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(),
                  let result = Int64(n.stringValue), result >= 0 else { return nil }
            return result
        }
        guard let info = try plist(["info", "-plist", dataPath]),
              let container = device(info["APFSContainerReference"]),
              let dataID = device(info["DeviceIdentifier"]),
              let tree = try plist(["apfs", "list", "-plist", container]),
              let containers = tree["Containers"] as? [Record],
              let current = containers.first(where: { $0["ContainerReference"] as? String == container }),
              let capacity = size(current["CapacityCeiling"]), capacity > 0,
              let free = size(current["CapacityFree"]), free <= capacity,
              let entries = current["Volumes"] as? [Record], entries.count <= 256 else { throw Failure.unavailable }

        var ids = Set<String>()
        var volumes = [Volume]()
        for entry in entries {
            guard let id = device(entry["DeviceIdentifier"]), ids.insert(id).inserted else { throw Failure.unavailable }
            let name = entry["Name"] as? String ?? id
            volumes.append(Volume(id: id, name: name.isEmpty ? id : name, roles: entry["Roles"] as? [String] ?? [],
                                  allocated: size(entry["CapacityInUse"])))
        }
        guard ids.contains(dataID) else { throw Failure.unavailable }
        volumes.sort { ($0.allocated ?? -1) > ($1.allocated ?? -1) }

        func snapshots(_ target: String) throws -> [Snapshot]? {
            guard let result = try plist(["apfs", "listSnapshots", "-plist", target]),
                  let list = result["Snapshots"] as? [Record], list.count <= 4096 else { return nil }
            var names = Set<String>()
            var rows = [Snapshot]()
            for entry in list {
                guard let name = entry["SnapshotName"] as? String ?? entry["Name"] as? String,
                      !name.isEmpty, names.insert(name).inserted else { return nil }
                let flag = (entry["Purgeable"] as? NSNumber).flatMap {
                    CFGetTypeID($0) == CFBooleanGetTypeID() ? $0.boolValue : nil
                }
                rows.append(Snapshot(id: name, purgeable: flag))
            }
            return rows.sorted { $0.id > $1.id }
        }
        if allocationOnly {
            return Self(container: container, capacity: capacity, free: free, available: nil, volumes: volumes,
                        stores: [], dataSnapshots: countSnapshots ? try snapshots(dataID) : nil, systemSnapshots: nil)
        }
        let data = try snapshots(dataID)
        let system = try snapshots("/")
        func status(_ result: Record?, for id: String) -> Store.Status {
            guard result?["DeviceIdentifier"] as? String == id else { return .unknown }
            switch result?["SMARTStatus"] as? String {
            case "Verified": return .verified
            case "Failing": return .failing
            case "Not Supported", "NotSupported": return .unsupported
            default: return .unknown
            }
        }
        var stores = [Store]()
        let physical = current["PhysicalStores"] as? [Record] ?? []
        if physical.count <= 8 {
            for store in physical {
                guard let id = device(store["DeviceIdentifier"]),
                      !stores.contains(where: { $0.id == id }) else { continue }
                let result = try plist(["info", "-plist", id])
                var reading = status(result, for: id)
                if reading == .unknown || reading == .unsupported,
                   result?["DeviceIdentifier"] as? String == id,
                   let parent = device(result?["ParentWholeDisk"]), id.hasPrefix(parent + "s") {
                    let whole = status(try plist(["info", "-plist", parent]), for: parent)
                    if whole != .unknown { reading = whole }
                }
                stores.append(Store(id: id, status: reading))
            }
        }
        return Self(container: container, capacity: capacity, free: free,
                    available: available.flatMap { (0...capacity).contains($0) ? $0 : nil },
                    volumes: volumes, stores: stores, dataSnapshots: data, systemSnapshots: system)
    }

    private static func diskutil(_ arguments: [String], deadline: ContinuousClock.Instant) throws -> Data? {
        guard ContinuousClock.now < deadline else { return nil }
        let task = Process()
        task.executableURL = URL(filePath: "/usr/sbin/diskutil")
        task.arguments = arguments
        task.currentDirectoryURL = URL(filePath: "/")
        task.environment = ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "LC_ALL": "C"]
        task.standardInput = FileHandle.nullDevice
        task.standardError = FileHandle.nullDevice
        let pipe = Pipe()
        task.standardOutput = pipe
        let fd = pipe.fileHandleForReading.fileDescriptor
        guard fcntl(fd, F_SETFL, O_NONBLOCK) >= 0 else { return nil }
        do { try task.run() } catch { return nil }
        defer {
            if task.isRunning {
                task.terminate()
                for _ in 0..<10 where task.isRunning { Thread.sleep(forTimeInterval: 0.05) }
                if task.isRunning { _ = kill(task.processIdentifier, SIGKILL) }
                task.waitUntilExit()
            }
        }
        let end = min(deadline, ContinuousClock.now + .seconds(5))
        var result = Data()
        var buffer = [UInt8](repeating: 0, count: 8192)
        while true {
            try Task.checkCancellation()
            guard ContinuousClock.now < end else { return nil }
            let running = task.isRunning
            let n = Darwin.read(fd, &buffer, buffer.count)
            if n > 0 {
                guard result.count + n <= 2_097_152 else { return nil }
                result.append(contentsOf: buffer.prefix(n))
                continue
            }
            if n < 0 && errno != EAGAIN && errno != EINTR { return nil }
            if !running { break }
            Thread.sleep(forTimeInterval: 0.025)
        }
        guard task.terminationReason == .exit, task.terminationStatus == 0 else { return nil }
        return result
    }
}
