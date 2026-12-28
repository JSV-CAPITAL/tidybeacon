import Darwin
import Foundation
import os

public enum FileUseFailure: String, Codable, Sendable, LocalizedError {
    case inUse, timedOut, deferred, permission, unverified, cancelled

    public var errorDescription: String? {
        switch self {
        case .inUse: "An open file was found. Close apps using it and review again."
        case .timedOut: "The file-use check timed out. Try again when your Mac is quieter."
        case .deferred: "File-use check skipped after an earlier timeout. Review again when your Mac is quieter."
        case .permission: "Access was denied while checking for open files. Check folder permissions."
        case .unverified: "Couldn’t verify file use. Check the location and try again."
        case .cancelled: "File-use check cancelled. No change made to this item."
        }
    }
}

/// A timeout belongs to one confirmed operation. Never reuse an idle verdict for another move.
public final class FileUseChecks: Sendable {
    @TaskLocal public static var current: FileUseChecks?
    private let stalled = OSAllocatedUnfairLock(initialState: false)
    private let stop: @Sendable () -> Bool
    private let progress: @Sendable () -> Void

    public init(shouldStop: @escaping @Sendable () -> Bool = { false },
                progress: @escaping @Sendable () -> Void = {}) {
        stop = shouldStop
        self.progress = progress
    }

    static func checkCancellation() throws {
        if Task.isCancelled || current?.stop() == true { throw FileUseFailure.cancelled }
    }

    static func query(_ paths: [String], shouldStop: () -> Bool, stopOnMatch: Bool,
                      timeout: Duration = .seconds(25)) throws -> Set<ino_t> {
        let operation = current
        func checkStop() throws {
            if Task.isCancelled || shouldStop() || operation?.stop() == true { throw FileUseFailure.cancelled }
        }
        try checkStop()
        guard operation?.stalled.withLock({ $0 }) != true else { throw FileUseFailure.deferred }
        guard !paths.isEmpty else { throw FileUseFailure.unverified }
        operation?.progress()
        let task = Process()
        let output = Pipe()
        let fd = output.fileHandleForReading.fileDescriptor
        guard fcntl(fd, F_SETFL, O_NONBLOCK) >= 0 else { throw FileUseFailure.unverified }
        task.executableURL = URL(fileURLWithPath: "/usr/sbin/lsof")
        task.arguments = ["-nPl", "-Fi"] + paths
        task.environment = ["LC_ALL": "C", "PATH": "/usr/bin:/bin:/usr/sbin:/sbin"]
        task.standardInput = FileHandle.nullDevice
        task.standardOutput = output
        task.standardError = output
        do { try task.run() }
        catch { throw FileUseFailure.unverified }
        defer {
            if task.isRunning {
                task.terminate()
                for _ in 0..<10 where task.isRunning { Thread.sleep(forTimeInterval: 0.01) }
                if task.isRunning { _ = kill(task.processIdentifier, SIGKILL) }
                task.waitUntilExit()
            }
        }
        let deadline = ContinuousClock.now + timeout
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 65_536)
        while true {
            try checkStop()
            guard ContinuousClock.now < deadline else {
                operation?.stalled.withLock { $0 = true }
                throw FileUseFailure.timedOut
            }
            let running = task.isRunning
            let n = Darwin.read(fd, &buffer, buffer.count)
            if n > 0 {
                guard data.count + n <= 8_388_608 else { throw FileUseFailure.unverified }
                data.append(contentsOf: buffer.prefix(n))
                if stopOnMatch, let open = parseOpenInodes(data, status: 0), !open.isEmpty {
                    throw FileUseFailure.inUse
                }
            } else if n < 0 && errno != EAGAIN && errno != EINTR {
                throw FileUseFailure.unverified
            } else if !running {
                guard n == 0, task.terminationReason == .exit else { throw FileUseFailure.unverified }
                return try result(data, status: task.terminationStatus)
            } else {
                var pending = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
                if Darwin.poll(&pending, 1, 50) < 0 && errno != EINTR { throw FileUseFailure.unverified }
            }
        }
    }

    static func result(_ data: Data, status: Int32) throws -> Set<ino_t> {
        if let open = parseOpenInodes(data, status: status) { return open }
        let message = String(decoding: data.prefix(8192), as: UTF8.self)
        if message.contains("Permission denied") || message.contains("Operation not permitted") {
            throw FileUseFailure.permission
        }
        throw FileUseFailure.unverified
    }

    // A single decision may require both a model and its lock tree to be idle.
    static func requireIdle(_ url: URL, regularFile: Bool = false, locks: URL? = nil,
                            shouldStop: () -> Bool = { false }) throws {
        let urls = [url] + (locks.map { [$0] } ?? [])
        func identity(_ item: URL) throws -> Stamp {
            let info = regularFile ? metadata(item) : directoryInfo(item)
            guard let info else {
                throw errno == EACCES || errno == EPERM ? FileUseFailure.permission : FileUseFailure.unverified
            }
            guard !regularFile || FileItem.capture(item) != nil else { throw FileUseFailure.unverified }
            return Stamp(info)
        }
        let before = try urls.map(identity)
        let paths = regularFile ? ["--", url.path] : urls.flatMap { ["+D", $0.path] }
        guard try query(paths, shouldStop: shouldStop, stopOnMatch: true).isEmpty else { throw FileUseFailure.inUse }
        guard try urls.map(identity) == before else { throw FileUseFailure.unverified }
        guard !shouldStop(), !Task.isCancelled, current?.stop() != true else { throw FileUseFailure.cancelled }
    }
}

func directoryIsIdle(_ dir: URL, regularFile: Bool = false, shouldStop: () -> Bool = { false }) -> Bool {
    (try? FileUseChecks.requireIdle(dir, regularFile: regularFile, shouldStop: shouldStop)) != nil
}

// lsof +D can report open files AND exit 1 if another path had no match.
func parseOpenInodes(_ data: Data, status: Int32) -> Set<ino_t>? {
    if data.isEmpty { return status == 1 ? [] : nil }
    guard status == 0 || status == 1, data.last == 10,
          let text = String(data: data, encoding: .ascii) else { return nil }
    var inodes = Set<ino_t>()
    enum Field { case pid, file, inode }
    var last: Field?
    for line in text.dropLast().split(separator: "\n", omittingEmptySubsequences: false) {
        switch line.first {
        case "p" where last == nil || last == .inode:
            guard Int32(line.dropFirst()) != nil else { return nil }
            last = .pid
        case "f" where last == .pid || last == .inode:
            guard line.count > 1 else { return nil }
            last = .file
        case "i" where last == .file:
            guard let number = ino_t(line.dropFirst()) else { return nil }
            inodes.insert(number)
            last = .inode
        default: return nil
        }
    }
    return last == .inode ? inodes : nil
}
