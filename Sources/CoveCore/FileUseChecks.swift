import AppKit
import Darwin
import Foundation
import Observation
import os

public enum FileUseFailure: String, Codable, Sendable, LocalizedError {
    case inUse, timedOut, deferred, permission, unverified, cancelled
    case browserRunning, buildBusy, transferring, keeperTransferring, moveBusy, movePermission, trashFull

    public var errorDescription: String? {
        switch self {
        case .inUse: "An open file was found. Close apps using it and review again."
        case .timedOut: "The file-use check timed out. Try again when your Mac is quieter."
        case .deferred: "File-use check skipped after an earlier timeout. Review again when your Mac is quieter."
        case .permission: "Access was denied while checking for open files. Check folder permissions."
        case .unverified: "Couldn’t verify file use. Check the location and try again."
        case .cancelled: "File-use check cancelled. No change made to this item."
        case .browserRunning: "Quit the browser using this cache and review again."
        case .buildBusy: "Quit Xcode and finish active builds before cleanup."
        case .transferring: "This download may be incomplete. Wait for it to finish, then rescan if it changed."
        case .keeperTransferring: "The copy you’re keeping may still be downloading. Wait for completion and compare again."
        case .moveBusy: "The item was busy. Close apps using it and eject any mounted installer before retrying."
        case .movePermission: "macOS denied access. Check permissions for this location and Trash before retrying."
        case .trashFull: "macOS reported insufficient space for the move. Check free space before retrying."
        }
    }

    static func moving(_ error: Error) -> Self? {
        let failure = error as NSError
        if failure.domain == NSPOSIXErrorDomain {
            switch Int32(exactly: failure.code) {
            case EBUSY, ETXTBSY, EAGAIN: return .moveBusy
            case EPERM, EACCES: return .movePermission
            case ENOSPC: return .trashFull
            default: return nil
            }
        }
        guard failure.domain == NSCocoaErrorDomain else { return nil }
        switch CocoaError.Code(rawValue: failure.code) {
        case .fileReadNoPermission, .fileWriteNoPermission: return .movePermission
        case .fileWriteOutOfSpace: return .trashFull
        case .fileLocking: return .moveBusy
        case .fileWriteUnknown, .fileReadUnknown:
            guard let cause = failure.userInfo[NSUnderlyingErrorKey] as? NSError,
                  cause.domain == NSPOSIXErrorDomain else { return nil }
            return moving(cause)
        default: return nil
        }
    }
}

/// A timeout belongs to one confirmed operation. Never reuse an idle verdict for another move.
public final class FileUseChecks: Sendable, Observable {
    @TaskLocal public static var current: FileUseChecks?
    public static let timeoutSeconds = 25
    private let observation = ObservationRegistrar()
    private let probe = OSAllocatedUnfairLock(initialState: Probe?.none)

    /// Only the active check holds a display name. No paths or pressure samples go into history.
    public struct Probe: Sendable {
        public let name: String
        private let start: ContinuousClock.Instant

        init(item: URL?, start: ContinuousClock.Instant = .now) {
            self.start = start
            let leaf = item?.lastPathComponent ?? ""
            if item == nil { name = "Trash on this volume" }
            else if leaf.isEmpty || leaf.contains("/") || leaf.rangeOfCharacter(from: .controlCharacters.union(.newlines)) != nil {
                name = "Selected item"
            } else { name = leaf }
        }

        public var elapsedSeconds: Int64 { max(0, start.duration(to: .now).components.seconds) }
    }

    public private(set) var activeProbe: Probe? {
        get {
            observation.access(self, keyPath: \.activeProbe)
            return probe.withLock { $0 }
        }
        set {
            observation.withMutation(of: self, keyPath: \.activeProbe) {
                probe.withLock { $0 = newValue }
            }
        }
    }

    private let stalled = OSAllocatedUnfairLock(initialState: false)
    public var timedOut: Bool { stalled.withLock { $0 } }
    private let holders = OSAllocatedUnfairLock(initialState: [String: (pid: pid_t, checked: Date)]())
    private let stop: @Sendable () -> Bool
    private let progress: @Sendable () -> Void

    public init(shouldStop: @escaping @Sendable () -> Bool = { false },
                progress: @escaping @Sendable () -> Void = {}) {
        stop = shouldStop
        self.progress = progress
    }

    /// Resolve names after the check, keeping app lookup outside the lsof deadline.
    public var blockingApps: [String: String] {
        holders.withLock { $0 }.compactMapValues { holder in
            guard let sample = AppUsage.read(pid: holder.pid),
                  let app = NSRunningApplication(processIdentifier: holder.pid),
                  !app.isTerminated, app.activationPolicy == .regular,
                  app.bundleURL?.pathExtension == "app", let name = app.localizedName,
                  let path = ProcessReport.path(holder.pid), path == app.executableURL?.path,
                  let live = AppUsage.read(pid: holder.pid) else { return nil }
            return Self.blockingName(name, sample: sample, live: live, checked: holder.checked)
        }
    }

    static func blockingName(_ name: String, sample: AppUsage, live: AppUsage, checked: Date) -> String? {
        let start = Double(sample.startSeconds) + Double(sample.startMicros) / 1_000_000
        guard start < checked.timeIntervalSince1970, live.sameProcess(as: sample),
              (1...100).contains(name.utf8.count), !name.contains("/"),
              name.rangeOfCharacter(from: .controlCharacters.union(.newlines)) == nil,
              !name.trimmingCharacters(in: .whitespaces).isEmpty else { return nil }
        return name
    }

    private static var loadAverage: Double? {
        var load = 0.0
        return getloadavg(&load, 1) == 1 && load.isFinite && load >= 0 ? load : nil
    }

    public static var highLoadAdvice: String? {
        loadAverage.flatMap { highLoadAdvice(load: $0, processors: ProcessInfo.processInfo.activeProcessorCount) }
    }

    static func highLoadAdvice(load: Double, processors: Int) -> String? {
        guard processors > 0, load.isFinite, load > Double(processors) else { return nil }
        return "System load was high over the last minute. File checks may finish faster after busy tasks settle."
    }

    /// Advisory only. Neither reading says whether an individual item is in use.
    public struct Pressure: Sendable {
        public let busy: Bool?
        public let filePercent: Int?

        init(load: Double?, processors: Int, openFiles: Int32?, limit: Int32?) {
            if let load, load.isFinite, load >= 0, processors > 0 {
                busy = FileUseChecks.highLoadAdvice(load: load, processors: processors) != nil
            } else { busy = nil }
            if let openFiles, let limit, limit > 0, openFiles >= 0 {
                filePercent = Int(openFiles) * 100 / Int(limit)
            } else { filePercent = nil }
        }

        public var warning: String? {
            if let filePercent, filePercent >= 90 {
                return "System open files at \(filePercent)% of the limit. Save work and close unused apps before retrying."
            }
            guard busy == true else { return nil }
            return "High system load. File checks may time out. Consider waiting for busy tasks to finish."
        }
    }

    public static var pressure: Pressure {
        func value(_ name: String) -> Int32? {
            var number: Int32 = 0
            var size = MemoryLayout.size(ofValue: number)
            guard sysctlbyname(name, &number, &size, nil, 0) == 0, size == MemoryLayout.size(ofValue: number) else { return nil }
            return number
        }
        return Pressure(load: loadAverage, processors: ProcessInfo.processInfo.activeProcessorCount,
                        openFiles: value("kern.num_files"), limit: value("kern.maxfiles"))
    }

    static func checkCancellation() throws {
        if Task.isCancelled || current?.stop() == true { throw FileUseFailure.cancelled }
    }

    static func query(_ paths: [String], shouldStop: () -> Bool, stopOnMatch: Bool,
                      timeout: Duration = .seconds(timeoutSeconds), item: URL? = nil,
                      completed: (Set<pid_t>, Date) -> Void = { _, _ in }) throws -> Set<ino_t> {
        let operation = current
        func checkStop() throws {
            if Task.isCancelled || shouldStop() || operation?.stop() == true { throw FileUseFailure.cancelled }
        }
        try checkStop()
        guard operation?.stalled.withLock({ $0 }) != true else { throw FileUseFailure.deferred }
        guard !paths.isEmpty else { throw FileUseFailure.unverified }
        operation?.activeProbe = Probe(item: item)
        defer { operation?.activeProbe = nil }
        operation?.progress()
        let task = Process()
        let output = Pipe()
        let fd = output.fileHandleForReading.fileDescriptor
        guard fcntl(fd, F_SETFL, O_NONBLOCK) >= 0 else { throw FileUseFailure.unverified }
        task.executableURL = URL(fileURLWithPath: "/usr/sbin/lsof")
        // The caller already supervises a disposable process. Avoid a fork and IPC for
        // each filesystem lookup without suppressing warnings or excluding any handles.
        task.arguments = ["-nPl", "-O", "-Fi"] + paths
        task.environment = ["LC_ALL": "C", "PATH": "/usr/bin:/bin:/usr/sbin:/sbin"]
        task.standardInput = FileHandle.nullDevice
        task.standardOutput = output
        task.standardError = output
        let deadline = ContinuousClock.now + timeout
        let checked = Date.now
        do { try task.run() }
        catch { throw FileUseFailure.unverified }
        defer {
            if task.isRunning {
                task.terminate()
                for _ in 0..<10 where task.isRunning { Thread.sleep(forTimeInterval: 0.01) }
                if task.isRunning { _ = kill(task.processIdentifier, SIGKILL) }
                // A blocked kernel call may outlast SIGKILL. Foundation reaps asynchronously.
                for _ in 0..<10 where task.isRunning { Thread.sleep(forTimeInterval: 0.01) }
            }
        }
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
                if stopOnMatch, let open = parseOpenInodes(data, status: 0, onMatch: { pid in
                    if let item { operation?.holders.withLock { $0[item.path] = (pid, checked) } }
                }), !open.isEmpty {
                    throw FileUseFailure.inUse
                }
            } else if n < 0 && errno != EAGAIN && errno != EINTR {
                throw FileUseFailure.unverified
            } else if !running {
                guard n == 0, task.terminationReason == .exit else { throw FileUseFailure.unverified }
                let status = task.terminationStatus
                var processes = Set<pid_t>()
                guard let inodes = parseFileUse(data, status: status, onProcess: { processes.insert($0) }) else {
                    return try result(data, status: status)
                }
                // A positive match with an incomplete search is sufficient to skip, never to quit.
                if status == 0 || inodes.isEmpty { completed(processes, checked) }
                return inodes
            } else if n == 0 {
                // The pipe can close before Foundation delivers the exit status. POLLHUP
                // returns immediately here and would spin a CPU on a busy Mac.
                Thread.sleep(forTimeInterval: 0.005)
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

    /// Read the complete response. The early-exit PID used for a skip label cannot authorize a quit.
    public static func blocker(at url: URL, regularFile: Bool, locks: URL? = nil) throws -> CleanupBlocker? {
        let urls = [url] + (locks.map { [$0] } ?? [])
        let before = try urls.map { try identity($0, regularFile: regularFile) }
        var single: (pid_t, Date)?
        let open = try query(arguments(urls, regularFile), shouldStop: { false }, stopOnMatch: false, item: url) { pids, date in
            if pids.count == 1, let pid = pids.first { single = (pid, date) }
        }
        guard try urls.map({ try identity($0, regularFile: regularFile) }) == before else { throw FileUseFailure.unverified }
        try checkCancellation()
        if open.isEmpty { return nil }
        guard let (pid, checked) = single, let app = CleanupBlocker.capture(pid: pid, checked: checked) else {
            throw FileUseFailure.inUse
        }
        return app
    }

    private static func identity(_ item: URL, regularFile: Bool) throws -> Stamp {
        if regularFile {
            guard directoryInfo(item.deletingLastPathComponent()) != nil, let info = metadata(item) else {
                throw errno == EACCES || errno == EPERM ? FileUseFailure.permission : FileUseFailure.unverified
            }
            guard FileItem.eligible(info) else { throw FileUseFailure.unverified }
            return Stamp(info)
        }
        guard let info = directoryInfo(item) else {
            throw errno == EACCES || errno == EPERM ? FileUseFailure.permission : FileUseFailure.unverified
        }
        return Stamp(info)
    }

    private static func arguments(_ urls: [URL], _ regular: Bool) -> [String] {
        regular ? ["--"] + urls.map(\.path) : urls.flatMap { ["+D", $0.path] }
    }

    // A single decision may require both a model and its lock tree to be idle.
    static func requireIdle(_ url: URL, regularFile: Bool = false, locks: URL? = nil,
                            shouldStop: () -> Bool = { false }) throws {
        let urls = [url] + (locks.map { [$0] } ?? [])
        current?.holders.withLock { $0[url.path] = nil }
        let before = try urls.map({ try identity($0, regularFile: regularFile) })
        let paths = arguments(urls, regularFile)
        guard try query(paths, shouldStop: shouldStop, stopOnMatch: true, item: url).isEmpty else { throw FileUseFailure.inUse }
        guard try urls.map({ try identity($0, regularFile: regularFile) }) == before else { throw FileUseFailure.unverified }
        guard !shouldStop(), !Task.isCancelled, current?.stop() != true else { throw FileUseFailure.cancelled }
    }
}

func directoryIsIdle(_ dir: URL, regularFile: Bool = false, shouldStop: () -> Bool = { false }) -> Bool {
    (try? FileUseChecks.requireIdle(dir, regularFile: regularFile, shouldStop: shouldStop)) != nil
}

// lsof +D can report open files AND exit 1 if another path had no match.
func parseOpenInodes(_ data: Data, status: Int32, onMatch: (pid_t) -> Void = { _ in }) -> Set<ino_t>? {
    parseFileUse(data, status: status, onProcess: { _ in }, onMatch: onMatch)
}

private func parseFileUse(_ data: Data, status: Int32, onProcess: (pid_t) -> Void,
                          onMatch: (pid_t) -> Void = { _ in }) -> Set<ino_t>? {
    if data.isEmpty { return status == 1 ? [] : nil }
    guard status == 0 || status == 1, data.last == 10,
          let text = String(data: data, encoding: .ascii) else { return nil }
    var inodes = Set<ino_t>()
    var firstPID: pid_t?
    enum Field { case pid, file, inode }
    var last: Field?
    for line in text.dropLast().split(separator: "\n", omittingEmptySubsequences: false) {
        switch line.first {
        case "p" where last == nil || last == .inode:
            guard let pid = pid_t(line.dropFirst()), pid >= 0 else { return nil }
            onProcess(pid)
            if firstPID == nil { firstPID = pid }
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
    guard last == .inode, let firstPID else { return nil }
    onMatch(firstPID)
    return inodes
}
