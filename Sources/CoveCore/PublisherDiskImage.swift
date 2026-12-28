import Darwin
import Foundation

/// Only a pinned Sparkle enclosure can reach this path. Never run a disk image's installer.
/// Finish detaching before the existing publisher exchange and recovery protocol can start.
enum PublisherDiskImage {
    private static let tool = "/usr/bin/hdiutil"

    static func extract(_ bytes: Data, into stage: URL, appName: String, authentic: (Data) -> Bool) throws {
        guard authentic(bytes), !appName.isEmpty, !appName.contains("/"), !appName.hasPrefix("."),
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
        var info = stat()
        guard fchmod(fd, 0o400) == 0, fstat(fd, &info) == 0 else { throw PublisherError.changed }
        func unchanged(cleanup: Bool = false) -> Bool {
            guard let parent = directoryInfo(stage), TrashRecovery.sameObject(Stamp(root), parent),
                  let folder = directoryInfo(mounts), TrashRecovery.sameObject(Stamp(container), folder),
                  let raw = metadata(image), raw.st_nlink == 1,
                  TrashRecovery.sameObject(Stamp(info), raw) else { return false }
            // Verification may set an xattr. Keep cleanup possible, never loosen the payload checks.
            return cleanup || (raw.st_size == bytes.count && Stamp(raw) == Stamp(info))
        }
        guard unchanged() else { throw PublisherError.changed }
        try Task.checkCancellation()
        let result = Result {
            // Let Disk Arbitration finish the bounded attach before responding to cancellation.
            try PublisherUpdate.run(tool, ["attach", "-readonly", "-nobrowse", "-noautoopen", "-noignorebadchecksums",
                                           "-owners", "off", "-verify", "-mountrandom", mounts.path, image.path],
                                    interruptible: false)
            try Task.checkCancellation()
            guard unchanged(), let volume = try singleVolume(mounts),
                  try attached(image, in: stage) == [volume.path] else { throw PublisherError.untrusted }
            let source = try payload(at: volume, appName: appName)
            try Task.checkCancellation()
            let target = stage.appending(component: source.lastPathComponent, directoryHint: .isDirectory)
            try FileManager.default.copyItem(at: source, to: target)
            guard unchanged(), directoryInfo(target) != nil else { throw PublisherError.changed }
        }
        // Even a failed or cancelled attach can leave a mount. Never recurse into an uncertain stage.
        do {
            guard unchanged(cleanup: true) else { throw PublisherError.changed }
            let paths = try attached(image, in: stage)
            if let first = paths.first {
                guard paths.allSatisfy({ path in
                    let url = URL(filePath: path, directoryHint: .isDirectory)
                    return url.deletingLastPathComponent().path == mounts.path && isMount(url, requireReadOnly: false)
                }) else { throw PublisherError.changed }
                try PublisherUpdate.run(tool, ["detach", first], interruptible: false)
            }
            guard unchanged(cleanup: true), try attached(image, in: stage).isEmpty,
                  rmdir(mounts.path) == 0, unlink(image.path) == 0 else { throw PublisherError.changed }
        } catch {
            throw PublisherError.inspect(stage.path)
        }
        try result.get()
        try Task.checkCancellation()
    }

    // Match this exact private image. Never eject another volume on the basis of its display name.
    private static func attached(_ image: URL, in stage: URL) throws -> [String] {
        let scratch = stage.appending(path: ".mount-info")
        let fd = Darwin.open(scratch.path, O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW_ANY | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw PublisherError.changed }
        let output = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? output.close() }
        guard unlink(scratch.path) == 0 else { throw PublisherError.changed }
        try PublisherUpdate.run(tool, ["info", "-plist"], output: output, interruptible: false)
        try output.seek(toOffset: 0)
        guard let data = try output.read(upToCount: 4_194_305), data.count <= 4_194_304,
              let plist = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let images = plist["images"] as? [[String: Any]] else { throw PublisherError.untrusted }
        let matches = images.filter { $0["image-path"] as? String == image.path }
        guard let match = matches.first else { return [] }
        guard matches.count == 1, let entities = match["system-entities"] as? [[String: Any]]
        else { throw PublisherError.changed }
        let paths = entities.compactMap { $0["mount-point"] as? String }
        guard !paths.isEmpty else { throw PublisherError.changed }
        return paths
    }

    private static func singleVolume(_ mounts: URL) throws -> URL? {
        let children = try FileManager.default.contentsOfDirectory(at: mounts, includingPropertiesForKeys: nil)
        guard children.count == 1, let volume = children.first, isMount(volume, requireReadOnly: true) else { return nil }
        return volume
    }

    private static func isMount(_ url: URL, requireReadOnly: Bool) -> Bool {
        let fd = Darwin.open(url.path, O_DIRECTORY | O_RDONLY | O_NOFOLLOW_ANY | O_CLOEXEC)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var fs = statfs()
        let required = UInt32(MNT_LOCAL | MNT_RDONLY | MNT_NOSUID | MNT_NODEV | MNT_DONTBROWSE)
        guard fstatfs(fd, &fs) == 0, !requireReadOnly || fs.f_flags & required == required else { return false }
        return withUnsafeBytes(of: fs.f_mntonname) { String(bytes: $0.prefix { $0 != 0 }, encoding: .utf8) == url.path }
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
