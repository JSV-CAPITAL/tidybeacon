import Darwin
import Foundation

public struct MalwareScanner: Sendable {
    let home: URL
    let applicationRoots: [URL]
    private let bin: URL?
    private let certs: URL?
    var watchLimits = WatchLimits()
    private static let engine = NSLock()
    private var definitions: URL { home.appending(path: "Library/Application Support/DiskCove/Definitions") }

    public init(home: URL = FileManager.default.homeDirectoryForCurrentUser) {
        self.home = home
        applicationRoots = [URL(filePath: "/Applications", directoryHint: .isDirectory),
                            home.appending(path: "Applications", directoryHint: .isDirectory)]
        certs = nil
        bin = ["/usr/local/clamav/bin", "/opt/homebrew/bin", "/usr/local/bin"].compactMap { path -> URL? in
            let folder = URL(filePath: path, directoryHint: .isDirectory)
            let resolved = folder.appending(path: "clamscan").resolvingSymlinksInPath().deletingLastPathComponent()
            if resolved.path != path {
                let cellar = folder.deletingLastPathComponent().appending(path: "Cellar/clamav")
                guard resolved.lastPathComponent == "bin",
                      resolved.deletingLastPathComponent().deletingLastPathComponent().path == cellar.path else { return nil }
            }
            return Self.executable(resolved, "clamscan") == nil ? nil : resolved
        }.first
    }

    init(home: URL, bin: URL, certs: URL? = nil) {
        self.home = home
        applicationRoots = [home.appending(path: "Applications", directoryHint: .isDirectory)]
        self.bin = bin
        self.certs = certs
    }

    private static func executable(_ folder: URL?, _ name: String) -> URL? {
        guard let folder, let parent = directoryInfo(folder), [0, getuid()].contains(parent.st_uid),
              parent.st_mode & 0o002 == 0 else { return nil }
        let url = folder.appending(path: name)
        guard let info = metadata(url), info.st_mode & S_IFMT == S_IFREG,
              [0, getuid()].contains(info.st_uid), info.st_mode & 0o6002 == 0,
              FileManager.default.isExecutableFile(atPath: url.path) else { return nil }
        return url
    }

    public static var running: Bool {
        guard engine.try() else { return true }
        engine.unlock()
        return false
    }

    public var installed: Bool { Self.executable(bin, "clamscan") != nil }
    public var canUpdate: Bool { Self.executable(bin, "freshclam") != nil }

    private func privateDatabase(create: Bool) -> Bool {
        let parent = definitions.deletingLastPathComponent()
        guard let support = directoryInfo(parent.deletingLastPathComponent()), support.st_uid == getuid(),
              support.st_mode & 0o022 == 0 else { return false }
        for folder in [parent, definitions] {
            if create, mkdir(folder.path, 0o700) != 0, errno != EEXIST { return false }
            guard let info = directoryInfo(folder), info.st_uid == getuid(),
                  info.st_mode & 0o022 == 0, info.st_dev == support.st_dev else { return false }
        }
        guard let files = try? FileManager.default.contentsOfDirectory(at: definitions, includingPropertiesForKeys: nil)
        else { return false }
        return files.allSatisfy { url in
            guard let info = metadata(url) else { return false }
            return info.st_mode & S_IFMT == S_IFREG && info.st_nlink == 1 && info.st_uid == getuid() &&
                info.st_mode & 0o022 == 0 && info.st_flags & UInt32(SF_DATALESS) == 0
        }
    }

    public enum Signatures: Equatable, Sendable {
        case missing, inaccessible, invalid, stale(Date), current(Date)

        public var date: Date? {
            switch self {
            case .stale(let date), .current(let date): date
            default: nil
            }
        }

        public var ready: Bool {
            if case .current = self { return true }
            return false
        }
    }

    public var signatures: Signatures {
        guard privateDatabase(create: false) else {
            return directoryInfo(definitions) == nil && errno == ENOENT ? .missing : .inaccessible
        }
        func database(_ base: String) -> URL? {
            ["cld", "cvd"].map { definitions.appending(path: "\(base).\($0)") }
                .first { metadata($0) != nil }
        }
        guard let main = database("main"), let daily = database("daily") else { return .missing }
        for database in [main, daily] {
            let fd = open(database.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW_ANY | O_NONBLOCK)
            guard fd >= 0 else { return .inaccessible }
            let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            defer { try? handle.close() }
            guard let header = try? handle.read(upToCount: 512), header.count == 512,
                  let text = String(data: header, encoding: .ascii), text.hasPrefix("ClamAV-VDB:"),
                  let last = text.split(separator: ":").last,
                  let seconds = TimeInterval(last.trimmingCharacters(in: .whitespacesAndNewlines)), seconds > 0,
                  seconds <= Date().timeIntervalSince1970 + 3600 else { return .invalid }
            if database == daily {
                let date = Date(timeIntervalSince1970: seconds)
                return date.timeIntervalSinceNow >= -7 * 86400 ? .current(date) : .stale(date)
            }
        }
        return .missing
    }

    public var definitionDate: Date? { signatures.date }
    public var ready: Bool { installed && signatures.ready }

    func scanIdentity() throws -> [Stamp] {
        guard let exe = Self.executable(bin, "clamscan"), ready else { throw Failure.definitions }
        let files = try FileManager.default.contentsOfDirectory(at: definitions, includingPropertiesForKeys: nil)
        return try ([exe] + files.sorted { $0.path < $1.path }).map {
            guard let info = metadata($0) else { throw Failure.definitions }
            return Stamp(info)
        }
    }

    enum Failure: LocalizedError {
        case unavailable, definitions, storage, update, failed, busy, scope, selfTest
        var errorDescription: String? {
            switch self {
            case .unavailable: "ClamAV is unavailable. Install clamscan and freshclam, then choose Check Again."
            case .definitions: "Signatures are missing, unreadable or over seven days old. Update signatures before scanning."
            case .storage: "Check access and ownership of TidyBeacon’s Definitions folder in Application Support. Links and shared writable files are blocked."
            case .update: "Couldn’t refresh signatures. Check access to Application Support, your connection and ClamAV version. Try again later."
            case .selfTest: "ClamAV didn’t return one clean result for the test file. Refresh signatures and run the self-test again."
            case .failed: "ClamAV couldn’t finish the scan. Check signatures and access, or try a smaller selection."
            case .busy: "A ClamAV operation is still finishing. Try again shortly."
            case .scope: "Choose a visible, local file or folder inside your home folder. Library and cloud storage are excluded."
            }
        }
    }

    public func update() throws {
        try update(check: {})
    }

    func update(check: () throws -> Void) throws {
        try invoke(.update, check: check)
        guard ready else { throw Failure.definitions }
    }

    public func selfTest() throws {
        try invoke(.selfTest)
    }

    enum Request {
        case update, files([String]), selfTest
    }

    @discardableResult
    func invoke(_ request: Request, check: () throws -> Void = {}) throws -> (Int32, Data) {
        guard Self.engine.try() else { throw Failure.busy }
        defer { Self.engine.unlock() }
        // The process-local lock cannot serialize freshclam with the app opening mid-pass.
        let lock = home.appending(path: "Library/Application Support/org.diskcove.app.clamav.lock")
        guard let owner = try InstanceLock(at: lock) else { throw Failure.busy }
        defer { withExtendedLifetime(owner) {} }
        try check()
        let updating: Bool
        if case .update = request { updating = true } else { updating = false }
        guard let tool = Self.executable(bin, updating ? "freshclam" : "clamscan") else { throw Failure.unavailable }
        let failure: Failure = updating ? .update : .failed
        let scratch = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        guard mkdir(scratch.path, 0o700) == 0 else { throw failure }
        defer { try? FileManager.default.removeItem(at: scratch) }
        let task = Process()
        task.executableURL = tool
        task.currentDirectoryURL = scratch
        task.environment = ["HOME": home.path, "PATH": "/usr/bin:/bin", "TMPDIR": scratch.path, "LANG": "en_US.UTF-8"]
        if let certs { task.environment?["CVD_CERTS_DIR"] = certs.path }
        let input = scratch.appending(path: "input")
        let sample = scratch.appending(path: "self-test.txt")
        var testFile: FileItem?
        let files: [String]
        switch request {
        case .update:
            guard privateDatabase(create: true) else { throw Failure.storage }
            try Data("DatabaseMirror database.clamav.net\n".utf8).write(to: input, options: .withoutOverwriting)
            task.arguments = ["--config-file=\(input.path)", "--datadir=\(definitions.path)"]
            files = []
        case .files(let paths): files = paths
        case .selfTest:
            guard !sample.path.contains("\n") else { throw Failure.selfTest }
            try Data("TidyBeacon local scanner self-test.\n".utf8).write(to: sample, options: .withoutOverwriting)
            guard let info = metadata(sample), let file = FileItem(sample, info: info) else { throw Failure.selfTest }
            testFile = file
            files = [sample.path]
        }
        if !updating {
            guard ready else { throw Failure.definitions }
            try Data((files.joined(separator: "\n") + "\n").utf8).write(to: input, options: .withoutOverwriting)
            task.arguments = ["--database=\(definitions.path)", "--tempdir=\(scratch.path)", "--stdout",
                "--no-summary", "--official-db-only=yes", "--fail-if-cvd-older-than=7",
                "--follow-dir-symlinks=0", "--follow-file-symlinks=0", "--alert-exceeds-max=yes",
                "--alert-encrypted=yes", "--max-filesize=100M", "--max-scansize=256M", "--file-list=\(input.path)"]
        }
        let pipe = Pipe()
        let fd = pipe.fileHandleForReading.fileDescriptor
        guard fcntl(fd, F_SETFL, O_NONBLOCK) >= 0 else { throw failure }
        task.standardInput = FileHandle.nullDevice
        task.standardOutput = pipe
        task.standardError = pipe
        try Task.checkCancellation()
        try check()
        do { try task.run() } catch { throw failure }
        defer {
            if task.isRunning {
                task.terminate()
                for _ in 0..<20 where task.isRunning { Thread.sleep(forTimeInterval: 0.05) }
                if task.isRunning { _ = kill(task.processIdentifier, SIGKILL) }
                task.waitUntilExit()
            }
        }
        var data = Data()
        var bytes = [UInt8](repeating: 0, count: 65536)
        let deadline = ContinuousClock.now + .seconds(updating ? 600 : (testFile == nil ? 3600 : 120))
        var nextCheck = ContinuousClock.now
        while true {
            try Task.checkCancellation()
            guard ContinuousClock.now < deadline else { throw failure }
            if updating && ContinuousClock.now >= nextCheck {
                try check()
                nextCheck = ContinuousClock.now + .milliseconds(500)
            }
            let running = task.isRunning
            let n = read(fd, &bytes, bytes.count)
            if n > 0 {
                guard data.count + n <= 33_554_432 else { throw failure }
                data.append(contentsOf: bytes.prefix(n))
            } else {
                if n < 0 && errno != EAGAIN && errno != EINTR { throw failure }
                if !running { break }
                Thread.sleep(forTimeInterval: 0.015)
            }
        }
        guard task.terminationReason == .exit, !updating || task.terminationStatus == 0 else { throw failure }
        if let testFile {
            guard task.terminationStatus == 0, ready, data == Data("\(sample.path): OK\n".utf8),
                  let info = metadata(sample), testFile.matches(info) else { throw Failure.selfTest }
        }
        return (task.terminationStatus, data)
    }
}
