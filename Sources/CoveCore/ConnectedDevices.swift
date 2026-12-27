import Darwin
import DiskArbitration
import Foundation
import IOKit

public struct ConnectedDrive: Identifiable, Sendable {
    public let url: URL
    public var id: URL { url }
    public var name: String { url.lastPathComponent }
    public let total: Int64?
    public let available: Int64?
    public let isReadOnly: Bool
    private let mountID: UInt64
    private let mediaID: UInt64?
    private let volumeID: String?
    public var identifiable: Bool { mediaID != nil || volumeID != nil }
    public let canEject: Bool
    public var lowSpace: Bool {
        guard !isReadOnly, let available, let total else { return false }
        return available < 20_000_000_000 && Double(available) / Double(total) < 0.10
    }

    init?(url: URL, local: Bool?, internalBus: Bool?, readOnly: Bool, mountID: UInt64,
          mediaID: UInt64?, volumeID: String?, total: Int64?, available: Int64?, home: URL) {
        guard local == true, internalBus == false, url.isFileURL, url.host()?.isEmpty != false,
              url.pathComponents.count == 3, url.path.hasPrefix("/Volumes/"),
              ![".", ".."].contains(url.lastPathComponent),
              url.path.rangeOfCharacter(from: .controlCharacters) == nil else { return nil }
        self.url = url
        self.isReadOnly = readOnly
        self.mountID = mountID
        self.mediaID = mediaID
        self.volumeID = volumeID.flatMap { $0.isEmpty ? nil : $0 }
        canEject = mediaID != nil && !home.pathComponents.starts(with: url.pathComponents)
        self.total = total.flatMap { $0 > 0 ? $0 : nil }
        if let total, let available, total > 0, (0...total).contains(available) {
            self.available = available
        } else {
            self.available = nil
        }
    }

    // A mount point and even its BSD name can be reused after unplugging a drive.
    private static func media(at url: URL) -> UInt64? {
        guard let session = DASessionCreate(nil),
              let disk = DADiskCreateFromVolumePath(nil, session, url as CFURL) else { return nil }
        let media = DADiskCopyIOMedia(disk)
        guard media != 0 else { return nil }
        defer { IOObjectRelease(media) }
        var entry: UInt64 = 0
        guard IORegistryEntryGetRegistryEntryID(media, &entry) == KERN_SUCCESS, entry != 0 else { return nil }
        return entry
    }

    // Use the kernel mount table first, so refreshing never walks directories or probes network shares.
    public static func mounted(only target: URL? = nil) -> [Self]? {
        var buffer: UnsafeMutablePointer<statfs>?
        let count = getmntinfo_r_np(&buffer, MNT_NOWAIT)
        guard count > 0, let buffer else { return nil }
        defer { free(buffer) }
        let keys: Set<URLResourceKey> = [.volumeIsLocalKey, .volumeIsInternalKey, .volumeURLKey,
                                         .volumeTotalCapacityKey, .volumeAvailableCapacityKey, .volumeUUIDStringKey]
        let home = FileManager.default.homeDirectoryForCurrentUser
        return UnsafeBufferPointer(start: buffer, count: Int(count)).compactMap { mount -> Self? in
            guard mount.f_flags & UInt32(MNT_LOCAL | MNT_DONTBROWSE | MNT_ROOTFS) == UInt32(MNT_LOCAL) else { return nil }
            let path = withUnsafeBytes(of: mount.f_mntonname) { String(bytes: $0.prefix { $0 != 0 }, encoding: .utf8) }
            guard let path, path.hasPrefix("/Volumes/"), target == nil || path == target?.path else { return nil }
            let url = URL(filePath: path, directoryHint: .isDirectory)
            guard url.pathComponents.count == 3, let values = try? url.resourceValues(forKeys: keys),
                  values.volume?.path == path, values.volumeIsInternal == false else { return nil }
            let fs = mount.f_fsid.val
            let mountID = UInt64(UInt32(bitPattern: fs.0)) << 32 | UInt64(UInt32(bitPattern: fs.1))
            return Self(url: url, local: values.volumeIsLocal, internalBus: values.volumeIsInternal,
                        readOnly: mount.f_flags & UInt32(MNT_RDONLY) != 0, mountID: mountID,
                        mediaID: media(at: url), volumeID: values.volumeUUIDString,
                        total: values.volumeTotalCapacity.map(Int64.init),
                        available: values.volumeAvailableCapacity.map(Int64.init), home: home)
        }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    func matches(_ current: Self?) -> Bool {
        guard identifiable, let current else { return false }
        return current.url.path == url.path && current.mediaID == mediaID && current.mountID == mountID
            && current.volumeID == volumeID && current.isReadOnly == isReadOnly
    }

    public func isCurrent() -> Bool {
        matches(Self.mounted(only: url)?.first)
    }

    public enum EjectError: LocalizedError {
        case changed, busy, failed

        public var errorDescription: String? {
            switch self {
            case .changed: "The drive changed or disconnected. Check the current list and try again."
            case .busy: "This disk is busy. Close open files and wait for copies or backups to finish, then try again."
            case .failed: "macOS couldn’t confirm ejection. Check all volumes on this disk in Finder before unplugging it."
            }
        }

        static func classify(_ error: NSError) -> Self {
            if (error.domain == NSCocoaErrorDomain && error.code == CocoaError.Code.fileManagerUnmountBusy.rawValue)
                || (error.domain == NSPOSIXErrorDomain && error.code == EBUSY)
                || error.userInfo[NSFileManagerUnmountDissentingProcessIdentifierErrorKey] != nil { return .busy }
            return .failed
        }
    }

    public func eject() async throws {
        guard canEject, let current = Self.mounted(only: url)?.first, current.canEject, matches(current) else {
            throw EjectError.changed
        }
        try await withCheckedThrowingContinuation { (reply: CheckedContinuation<Void, Error>) in
            FileManager.default.unmountVolume(at: current.url, options: [.allPartitionsAndEjectDisk, .withoutUI]) { error in
                if let error { reply.resume(throwing: EjectError.classify(error as NSError)) }
                else { reply.resume() }
            }
        }
        guard Self.mounted(only: url)?.isEmpty == true else { throw EjectError.failed }
    }
}

public struct ConnectedAccessory: Identifiable, Sendable {
    public let id: UInt64
    public let name: String
    public let transport: String
    public let percent: Int?
    public var lowBattery: Bool { percent.map { $0 <= 20 } ?? false }

    init?(id: UInt64, name: String?, transport: String?, builtIn: Bool, percent: NSNumber?) {
        guard !builtIn, let transport, ["Bluetooth", "Bluetooth Low Energy", "USB"].contains(transport),
              let name = name?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty,
              name.rangeOfCharacter(from: .controlCharacters) == nil else { return nil }
        self.id = id
        self.name = String(name.prefix(128))
        self.transport = transport
        if let percent, CFGetTypeID(percent) != CFBooleanGetTypeID(),
           let value = Int(exactly: percent.doubleValue), (0...100).contains(value) {
            self.percent = value
        } else { self.percent = nil }
    }

    // A single keyboard may publish separate services for typing and media keys.
    // Only combine interfaces with a shared hardware location, never on name alone.
    static func grouped(_ services: [(item: Self, location: UInt32?)]) -> [Self] {
        struct Device: Hashable {
            let name: String
            let transport: String
            let location: UInt32
        }
        var seen = Set<Device>()
        return services.sorted {
            ($0.item.percent ?? 101, $0.item.name, $0.item.id) < ($1.item.percent ?? 101, $1.item.name, $1.item.id)
        }.compactMap { item, location in
            guard let location, location != 0 else { return item }
            let key = Device(name: item.name, transport: item.transport, location: location)
            return seen.insert(key).inserted ? item : nil
        }
    }

    /// Read only public registry properties. Never open an input device or request Bluetooth discovery.
    public static func connected() -> [Self]? {
        var iterator: io_iterator_t = 0
        guard let match = IOServiceMatching("IOHIDEventService"),
              IOServiceGetMatchingServices(kIOMainPortDefault, match, &iterator) == KERN_SUCCESS else { return nil }
        defer { IOObjectRelease(iterator) }
        var result = [(item: Self, location: UInt32?)]()
        while true {
            let service = IOIteratorNext(iterator)
            guard service != 0 else { break }
            defer { IOObjectRelease(service) }
            func property(_ key: String) -> Any? {
                IORegistryEntryCreateCFProperty(service, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue()
            }
            var id: UInt64 = 0
            guard IORegistryEntryGetRegistryEntryID(service, &id) == KERN_SUCCESS,
                  let accessory = Self(id: id, name: property("Product") as? String,
                                       transport: property("Transport") as? String,
                                       builtIn: property("Built-In") as? Bool == true,
                                       percent: property("BatteryPercent") as? NSNumber) else { continue }
            result.append((accessory, property("LocationID") as? UInt32))
        }
        return grouped(result)
    }
}
