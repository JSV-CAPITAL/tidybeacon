import Darwin
import Foundation

extension AdvancedStorage {
    private struct Inventory: Decodable {
        struct Device: Decodable {
            let name: String
            let udid: String
            let isAvailable: Bool?
            let dataPathSize: Int64?
            let state: String?
            let lastBootedAt: String?
        }
        struct Runtime: Decodable {
            let name: String
            let version: String
            let identifier: String
            let isAvailable: Bool?
            let bundlePath: String?

            var platform: String { String(identifier.prefix { $0 != "-" }) }
        }
        let devices: [String: [Device]]
        let runtimes: [Runtime]
    }

    func simulators(_ data: Data, ignoring ignored: IgnoreList, report: inout Report) throws {
        let inventory = try JSONDecoder().decode(Inventory.self, from: data)
        let devices = home.appending(path: "Library/Developer/CoreSimulator/Devices", directoryHint: .isDirectory)
        for device in inventory.devices.values.joined() {
            try Task.checkCancellation()
            let boot = device.lastBootedAt.flatMap { try? Date.ISO8601FormatStyle(includingFractionalSeconds: $0.contains(".")).parse($0) }
            let kind: Kind
            if device.isAvailable == false {
                kind = .simulator
            } else if device.isAvailable == true, device.state == "Shutdown",
                      let boot, boot.timeIntervalSince1970 > 0, now().timeIntervalSince(boot) > 90 * 86_400 {
                kind = .inactive
            } else { continue }
            guard let id = UUID(uuidString: device.udid) else { report.skipped += 1; continue }
            // Never follow a device path supplied by simctl outside this account's device folder.
            let dir = devices.appending(component: id.uuidString, directoryHint: .isDirectory)
            guard !ignored.overlaps(dir) else { continue }
            guard safe(dir) else { report.skipped += 1; continue }
            let bytes: Int64?
            if let size = device.dataPathSize, size > 0 { bytes = size }
            else { bytes = try ToolItem.allocatedSize(dir) }
            report.entries.append(Entry(kind: kind, name: device.name, url: dir, bytes: bytes,
                                        modified: boot, selection: nil))
        }
        let installed = inventory.runtimes.filter {
            $0.identifier.hasPrefix("com.apple.CoreSimulator.SimRuntime.") && $0.bundlePath != nil
                && $0.version.wholeMatch(of: /[0-9]+(\.[0-9]+)*/) != nil
        }
        for runtime in installed {
            guard installed.contains(where: {
                $0.platform == runtime.platform && $0.isAvailable == true
                    && $0.version.compare(runtime.version, options: .numeric) == .orderedDescending
            }) else { continue }
            // A mounted runtime is not an estimate of its backing image's allocation.
            report.entries.append(Entry(kind: .runtime, name: runtime.name, url: nil, bytes: nil,
                                        modified: nil, selection: nil))
        }
    }

    static func simulatorList() throws -> Data? {
        // Avoid triggering a command-line tools install prompt on Macs without Xcode.
        guard let output = try command("/usr/bin/xcode-select", ["-p"]) else { return nil }
        let developer = String(decoding: output, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        guard developer.hasSuffix(".app/Contents/Developer"),
              FileManager.default.isExecutableFile(atPath: developer + "/usr/bin/simctl") else { return nil }
        return try command("/usr/bin/xcrun", ["simctl", "list", "--json"])
    }

    private static func command(_ executable: String, _ args: [String]) throws -> Data? {
        let task = Process()
        let pipe = Pipe()
        let fd = pipe.fileHandleForReading.fileDescriptor
        guard fcntl(fd, F_SETFL, O_NONBLOCK) >= 0 else { return nil }
        task.executableURL = URL(filePath: executable)
        task.currentDirectoryURL = URL(filePath: "/")
        task.environment = ["HOME": FileManager.default.homeDirectoryForCurrentUser.path,
                            "PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "USER": NSUserName()]
        task.arguments = args
        task.standardInput = FileHandle.nullDevice
        task.standardError = FileHandle.nullDevice
        task.standardOutput = pipe
        try task.run()
        defer { if task.isRunning { task.terminate() } }
        let deadline = ContinuousClock.now + .seconds(15)
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 32_768)
        while true {
            try Task.checkCancellation()
            guard ContinuousClock.now < deadline else { return nil }
            let running = task.isRunning
            let count = Darwin.read(fd, &buffer, buffer.count)
            if count > 0 {
                guard data.count + count <= 8_388_608 else { return nil }
                data.append(contentsOf: buffer.prefix(count))
            } else if count < 0, errno != EAGAIN && errno != EINTR {
                return nil
            } else if !running {
                return task.terminationReason == .exit && task.terminationStatus == 0 ? data : nil
            } else {
                Thread.sleep(forTimeInterval: 0.05)
            }
        }
    }
}
