import Darwin
import Foundation

/// A snapshot of what Software Update offers. Only System Settings handles installation.
public struct SystemUpdateReport: Sendable {
    public struct Item: Identifiable, Sendable {
        public let id: String
        public let title: String
        public let version: String
        public let restart: Bool
    }

    public let items: [Item]
    public let date = Date()

    private enum Failure: LocalizedError {
        case unavailable, timeout

        var errorDescription: String? {
            switch self {
            case .unavailable: "Couldn’t confirm Apple’s update list. Check System Settings → General → Software Update."
            case .timeout: "Apple’s update check timed out. Try again later or check Software Update in System Settings."
            }
        }
    }

    public static func check() throws -> Self {
        try Task.checkCancellation()
        let task = Process()
        task.executableURL = URL(filePath: "/usr/sbin/softwareupdate")
        task.arguments = ["--list"]
        task.environment = ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "LANG": "en_US.UTF-8", "LC_ALL": "C"]
        task.currentDirectoryURL = URL(filePath: "/")
        task.standardInput = FileHandle.nullDevice
        let pipe = Pipe()
        let fd = pipe.fileHandleForReading.fileDescriptor
        guard fcntl(fd, F_SETFL, O_NONBLOCK) >= 0 else { throw Failure.unavailable }
        // Some macOS versions write the no-updates message to stderr.
        task.standardOutput = pipe
        task.standardError = pipe
        do { try task.run() } catch { throw Failure.unavailable }
        defer {
            if task.isRunning {
                task.terminate()
                for _ in 0..<20 where task.isRunning { Thread.sleep(forTimeInterval: 0.05) }
                if task.isRunning { _ = kill(task.processIdentifier, SIGKILL) }
                task.waitUntilExit()
            }
        }
        let deadline = ContinuousClock.now + .seconds(90)
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 8192)
        while true {
            try Task.checkCancellation()
            guard ContinuousClock.now < deadline else { throw Failure.timeout }
            let running = task.isRunning
            let n = Darwin.read(fd, &buffer, buffer.count)
            if n > 0 {
                guard data.count + n <= 262_144 else { throw Failure.unavailable }
                data.append(contentsOf: buffer.prefix(n))
                continue
            }
            if n < 0 && errno != EAGAIN && errno != EINTR { throw Failure.unavailable }
            if !running { break }
            Thread.sleep(forTimeInterval: 0.05)
        }
        guard task.terminationReason == .exit, task.terminationStatus == 0,
              let text = String(data: data, encoding: .utf8) else { throw Failure.unavailable }
        return try parse(text)
    }

    static func parse(_ output: String) throws -> Self {
        // Never infer an up-to-date Mac from empty, localized or truncated command output.
        let lines = output.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && $0 != "Software Update Tool" && $0 != "Finding available software" }
        if lines == ["No new software available."] { return Self(items: []) }
        guard lines.first == "Software Update found the following new or updated software:",
              lines.count >= 3, lines.count % 2 == 1 else { throw Failure.unavailable }
        var items = [Item]()
        var labels = Set<String>()
        for index in stride(from: 1, to: lines.count, by: 2) {
            let label = lines[index], detail = lines[index + 1]
            guard label.utf8.count <= 512, detail.utf8.count <= 2048,
                  (label + detail).rangeOfCharacter(from: .controlCharacters) == nil,
                  let name = label.wholeMatch(of: /[*-] Label: (.+)/),
                  labels.insert(String(name.1)).inserted,
                  let match = detail.wholeMatch(of: /Title: (.+?), Version: ([^,]+), Size: .+/)
            else { throw Failure.unavailable }
            items.append(Item(id: String(name.1), title: String(match.1), version: String(match.2),
                              restart: detail.contains("Action: restart")))
        }
        return Self(items: items)
    }
}
