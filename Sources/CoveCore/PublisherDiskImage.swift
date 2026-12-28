import Darwin
import Foundation

/// Only a pinned Sparkle enclosure can reach this path. Never run a disk image's installer.
/// Finish detaching before the existing publisher exchange and recovery protocol can start.
enum PublisherDiskImage {
    private static let tool = "/usr/bin/hdiutil"

    struct Checkpoint: Codable, Equatable, Sendable {
        let parent, stage, container, image: Stamp
        let size: Int64
        var volume: Volume?
        var mounted: Bool { volume != nil }
    }

    struct Volume: Codable, Equatable, Sendable {
        let name, device: String
        let root: Stamp
        let mountID, mediaID: UInt64
    }

    static func extract(_ bytes: Data, into stage: URL, appName: String, authentic: (Data) -> Bool,
                        checkpoint: (Checkpoint) throws -> Void = { _ in }) throws {
        guard authentic(bytes), !appName.isEmpty, !appName.contains("/"), !appName.hasPrefix("."),
              let parent = directoryInfo(stage.deletingLastPathComponent()),
              let root = directoryInfo(stage), root.st_uid == getuid(), root.st_mode & 0o077 == 0,
              try FileManager.default.contentsOfDirectory(atPath: stage.path).isEmpty
        else { throw PublisherError.untrusted }
        let image = stage.appending(path: "release.dmg")
        let mounts = stage.appending(path: "volumes", directoryHint: .isDirectory)
        guard mkdir(mounts.path, 0o700) == 0, let container = directoryInfo(mounts) else { throw PublisherError.changed }
        let fd = Darwin.open(image.path, O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW_ANY | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw PublisherError.changed }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? file.close() }
        try file.write(contentsOf: bytes)
        try file.synchronize()
        var info = stat()
        guard fchmod(fd, 0o400) == 0, fstat(fd, &info) == 0 else { throw PublisherError.changed }
        var saved = Checkpoint(parent: Stamp(parent), stage: Stamp(root), container: Stamp(container),
                               image: Stamp(info), size: Int64(bytes.count))
        guard try files(saved, in: stage) == (true, true) else { throw PublisherError.changed }
        try checkpoint(saved)
        try Task.checkCancellation()
        guard try files(saved, in: stage) == (true, true) else { throw PublisherError.changed }
        let result = Result {
            // Let Disk Arbitration finish the bounded attach before responding to cancellation.
            try PublisherUpdate.run(tool, ["attach", "-readonly", "-nobrowse", "-noautoopen", "-noignorebadchecksums",
                                           "-owners", "off", "-verify", "-mountrandom", mounts.path, image.path],
                                    interruptible: false)
            guard let (volume, identity) = try current(saved, in: stage, report: inventory())
            else { throw PublisherError.untrusted }
            saved.volume = identity
            try checkpoint(saved)
            try Task.checkCancellation()
            guard try files(saved, in: stage) == (true, true),
                  try measure(volume) == identity else { throw PublisherError.changed }
            let source = try payload(at: volume, appName: appName)
            try Task.checkCancellation()
            let target = stage.appending(component: source.lastPathComponent, directoryHint: .isDirectory)
            try FileManager.default.copyItem(at: source, to: target)
            guard try files(saved, in: stage) == (true, true), directoryInfo(target) != nil else { throw PublisherError.changed }
        }
        // Even a failed or cancelled attach can leave a mount. Never recurse into an uncertain stage.
        do {
            if let (volume, identity) = try current(saved, in: stage, report: inventory()) {
                guard saved.volume == identity else { throw PublisherError.changed }
                try PublisherUpdate.run(tool, ["detach", volume.path], interruptible: false)
            }
            guard try current(saved, in: stage, report: inventory()) == nil,
                  try files(saved, in: stage) == (true, true),
                  rmdir(mounts.path) == 0, unlink(image.path) == 0 else { throw PublisherError.changed }
        } catch {
            throw PublisherError.inspect(stage.path)
        }
        try result.get()
        try Task.checkCancellation()
    }

    // A journal can only confirm a live observation. No saved string is used to construct a detach command.
    static func inspect(_ saved: Checkpoint, in stage: URL) throws -> URL? {
        try inspect(saved, in: stage, report: inventory())
    }

    static func inspect(_ saved: Checkpoint, in stage: URL, report: Data,
                        sample: (URL) throws -> Volume = measure) throws -> URL? {
        guard let (volume, identity) = try current(saved, in: stage, report: report, sample: sample) else { return nil }
        guard identity == saved.volume else { throw PublisherError.changed }
        return volume
    }

    // For a separately confirmed recovery. Leave both the image and the staging folder untouched.
    static func eject(_ saved: Checkpoint, in stage: URL) throws {
        try Task.checkCancellation()
        guard saved.mounted, let volume = try inspect(saved, in: stage) else { throw PublisherError.changed }
        try Task.checkCancellation()
        try PublisherUpdate.run(tool, ["detach", volume.path], interruptible: false)
        guard try inspect(saved, in: stage) == nil else { throw PublisherError.changed }
    }

    // Cleanup can stop between rmdir and unlink. Missing is safe only when explicitly confirmed by lstat.
    private static func files(_ saved: Checkpoint, in stage: URL) throws
        -> (image: Bool, container: Bool) {
        guard let parent = directoryInfo(stage.deletingLastPathComponent()), TrashRecovery.sameObject(saved.parent, parent),
              let root = directoryInfo(stage), TrashRecovery.sameObject(saved.stage, root),
              root.st_dev == parent.st_dev, root.st_uid == getuid(), root.st_mode & 0o077 == 0
        else { throw PublisherError.changed }
        let image = metadata(stage.appending(path: "release.dmg"))
        if let image {
            guard image.st_mode & S_IFMT == S_IFREG, image.st_mode & 0o777 == 0o400,
                  image.st_uid == getuid(), image.st_dev == root.st_dev, image.st_nlink == 1,
                  image.st_size == saved.size, saved.size > 0, TrashRecovery.sameObject(saved.image, image),
                  Stamp(image) == saved.image else { throw PublisherError.changed }
        } else if errno != ENOENT { throw PublisherError.changed }
        let mounts = stage.appending(path: "volumes", directoryHint: .isDirectory)
        let container = metadata(mounts)
        if let container {
            guard container.st_uid == getuid(), container.st_mode & 0o077 == 0,
                  container.st_dev == root.st_dev, TrashRecovery.sameObject(saved.container, container),
                  let checked = directoryInfo(mounts), Stamp(checked) == Stamp(container)
            else { throw PublisherError.changed }
        } else if errno != ENOENT { throw PublisherError.changed }
        return (image != nil, container != nil)
    }

    private static func current(_ saved: Checkpoint, in stage: URL, report: Data,
                                sample: (URL) throws -> Volume = measure) throws
        -> (URL, Volume)? {
        let present = try files(saved, in: stage)
        let mounts = stage.appending(path: "volumes", directoryHint: .isDirectory)
        let children = present.container ? try FileManager.default.contentsOfDirectory(
            at: mounts, includingPropertiesForKeys: nil) : []
        guard let attachment = try attachment(in: report, stage: stage) else {
            guard children.isEmpty else { throw PublisherError.changed }
            return nil
        }
        guard present.image, children.count == 1, let volume = children.first,
              volume.path == attachment.path, volume.deletingLastPathComponent().path == mounts.path,
              directoryInfo(volume) != nil,
              try files(saved, in: stage) == present else { throw PublisherError.changed }
        let identity = try sample(volume)
        guard identity.device == attachment.device else { throw PublisherError.changed }
        return (volume, identity)
    }

    struct Attachment: Equatable {
        let path, device: String
    }

    static func attachment(in report: Data, stage: URL) throws -> Attachment? {
        guard report.count <= 4_194_304,
              let plist = try PropertyListSerialization.propertyList(from: report, format: nil) as? [String: Any],
              let images = plist["images"] as? [[String: Any]] else { throw PublisherError.untrusted }
        let expected = stage.appending(path: "release.dmg").path
        let mounts = stage.appending(path: "volumes", directoryHint: .isDirectory).path
        var result: Attachment?
        var devices = Set<String>()
        for entry in images {
            guard let path = entry["image-path"] as? String,
                  let entities = entry["system-entities"] as? [[String: Any]] else { throw PublisherError.changed }
            let matches = path == expected
            if matches {
                guard result == nil, entry["shadow-path"] == nil,
                      entry["writeable"] as? Bool == false, entry["owner-uid"] as? UInt32 == getuid()
                else { throw PublisherError.changed }
            } else if path.hasPrefix(stage.path + "/") { throw PublisherError.changed }
            for entity in entities where entity["mount-point"] != nil {
                guard let point = entity["mount-point"] as? String, let device = entity["dev-entry"] as? String,
                      devices.insert(device).inserted else { throw PublisherError.changed }
                if matches {
                    let name = point.dropFirst(mounts.count + 1)
                    guard result == nil, device.wholeMatch(of: /\/dev\/disk[0-9]+(s[0-9]+)*/) != nil,
                          point.hasPrefix(mounts + "/"), !name.isEmpty, !name.contains("/"),
                          name != ".", name != ".." else { throw PublisherError.changed }
                    result = Attachment(path: point, device: device)
                } else if point == stage.path || point.hasPrefix(stage.path + "/") {
                    throw PublisherError.changed
                }
            }
            if matches && result == nil { throw PublisherError.changed }
        }
        return result
    }

    private static func measure(_ url: URL) throws -> Volume {
        let fd = Darwin.open(url.path, O_DIRECTORY | O_RDONLY | O_NOFOLLOW_ANY | O_CLOEXEC)
        guard fd >= 0 else { throw PublisherError.changed }
        defer { close(fd) }
        var fs = statfs()
        var root = stat()
        let required = UInt32(MNT_LOCAL | MNT_RDONLY | MNT_NOSUID | MNT_NODEV | MNT_DONTBROWSE)
        guard fstat(fd, &root) == 0, fstatfs(fd, &fs) == 0, fs.f_flags & required == required else { throw PublisherError.changed }
        let path = withUnsafeBytes(of: fs.f_mntonname) { String(bytes: $0.prefix { $0 != 0 }, encoding: .utf8) }
        let device = withUnsafeBytes(of: fs.f_mntfromname) { String(bytes: $0.prefix { $0 != 0 }, encoding: .utf8) }
        guard path == url.path, let device, let media = ConnectedDrive.media(at: url),
              let current = directoryInfo(url), Stamp(current) == Stamp(root) else { throw PublisherError.changed }
        let id = fs.f_fsid.val
        return Volume(name: url.lastPathComponent, device: device, root: Stamp(root),
                      mountID: UInt64(UInt32(bitPattern: id.0)) << 32 | UInt64(UInt32(bitPattern: id.1)), mediaID: media)
    }

    // Read-only even when a stored stage has been replaced. No scratch file or recursive filesystem search.
    private static func inventory() throws -> Data {
        let process = Process()
        let pipe = Pipe()
        let fd = pipe.fileHandleForReading.fileDescriptor
        guard fcntl(fd, F_SETFL, O_NONBLOCK) >= 0 else { throw PublisherError.untrusted }
        process.executableURL = URL(filePath: tool)
        process.arguments = ["info", "-plist"]
        process.environment = ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin"]
        process.standardInput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        process.standardOutput = pipe
        try process.run()
        defer {
            if process.isRunning {
                process.terminate()
                for _ in 0..<10 where process.isRunning { Thread.sleep(forTimeInterval: 0.05) }
                if process.isRunning { _ = kill(process.processIdentifier, SIGKILL) }
                process.waitUntilExit()
            }
        }
        var result = Data()
        var buffer = [UInt8](repeating: 0, count: 65_536)
        let deadline = ContinuousClock.now + .seconds(15)
        while true {
            guard ContinuousClock.now < deadline else { throw PublisherError.timeout }
            let running = process.isRunning
            let count = Darwin.read(fd, &buffer, buffer.count)
            if count > 0 {
                guard result.count + count <= 4_194_304 else { throw PublisherError.untrusted }
                result.append(contentsOf: buffer.prefix(count))
            } else if !running && (count == 0 || errno == EAGAIN) {
                break
            } else if count == 0 || errno == EAGAIN || errno == EINTR {
                Thread.sleep(forTimeInterval: 0.01)
            } else { throw PublisherError.untrusted }
        }
        guard process.terminationReason == .exit, process.terminationStatus == 0 else { throw PublisherError.untrusted }
        return result
    }

    static func payload(at volume: URL, appName: String) throws -> URL {
        let name = appName + ".app"
        let fm = FileManager.default
        let names = try fm.contentsOfDirectory(atPath: volume.path)
        let source = volume.appending(component: name, directoryHint: .isDirectory)
        guard names.contains(name), let root = directoryInfo(volume), let app = directoryInfo(source),
              app.st_dev == root.st_dev else { throw PublisherError.untrusted }
        for entry in names where entry != name {
            if entry == "Applications",
               (try? fm.destinationOfSymbolicLink(atPath: volume.appending(component: entry).path)) == "/Applications" {
                continue
            }
            guard entry.hasPrefix("."), !["app", "pkg", "mpkg", "dmg"].contains((entry as NSString).pathExtension.lowercased())
            else { throw PublisherError.untrusted }
        }
        return source
    }
}
