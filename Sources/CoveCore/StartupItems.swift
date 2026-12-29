import Darwin
import Foundation
import CryptoKit

public struct StartupItem: Identifiable, Equatable, Sendable {
    public enum Source: String, Sendable {
        case userAgent = "Your launch agent"
        case sharedAgent = "Shared launch agent"
        case daemon = "System daemon"
    }

    public var id: URL { url }
    public let url: URL
    public let label: String
    public let program: String?
    public let source: Source
    public let enabled: Bool?
    public fileprivate(set) var blocked: String?
    // A read-only item can be entirely normal, e.g. an administrator-managed daemon.
    public fileprivate(set) var needsReview = false
    fileprivate let stamp: Stamp
    fileprivate let override: Bool?
    let executable: Stamp?
    fileprivate let arguments: Data
    fileprivate let schedule: Data

    // Labels are supplied by the plist. They can explain intent but never authorize changes.
    public var explanation: String? {
        switch label {
        case "com.google.keystone.agent", "com.google.keystone.xpcservice", "com.google.GoogleUpdater.wake":
            "Google update checks. Disabling can delay browser fixes."
        case "com.microsoft.update.agent", "com.microsoft.autoupdate.helper":
            "Microsoft AutoUpdate checks for new versions of Microsoft apps."
        case "com.microsoft.OneDriveStandaloneUpdater", "com.dropbox.DropboxMacUpdate.agent":
            "Updates the sync client. Check its own settings before changing startup."
        case "com.docker.vmnetd", "com.docker.socket":
            "Supports Docker Desktop networking or socket access. Containers may rely on it."
        case "us.zoom.ZoomDaemon", "us.zoom.updater", "us.zoom.updater.login.check":
            "Supports Zoom installation or update checks."
        default:
            label.hasPrefix("homebrew.mxcl.") ? "Homebrew service. Check which projects rely on it before disabling startup." : nil
        }
    }

    public var appContainer: String? {
        guard let program, let range = program.range(of: ".app/Contents/"),
              !program.contains("/../"), !program.contains("/./"), !program.contains("//") else { return nil }
        let path = String(program[..<range.lowerBound])
        return path.split(separator: "/").last.map(String.init)
    }

    var pathKey: String { Data(SHA256.hash(data: Data(url.path.utf8))).base64EncodedString() }
    fileprivate var targetKey: String {
        Data(SHA256.hash(data: Data("\(label)\u{0}\(program ?? "")".utf8))).base64EncodedString()
    }
}

/// Local scan details only. Neither paths nor read errors are part of a saved baseline.
public struct BackgroundIssue: Sendable {
    public let url: URL
    public let reason: String
}

public struct StartupReport: Sendable {
    public let items: [StartupItem]
    public let skipped: Int
    public let warnings: [String]
    public let issues: [BackgroundIssue]
    fileprivate let emptyFiles: [URL: Stamp]
    public var placeholders: [URL] { emptyFiles.keys.sorted { $0.path < $1.path } }
    fileprivate let readable: Bool

    public struct Baseline: Codable, Sendable {
        public let date: Date
        fileprivate var targets: [String: String]
        fileprivate struct Facts: Codable, Sendable {
            let arguments: Data
            let schedule: Data
            let executable: Data?
        }
        fileprivate var facts: [String: Facts]?
        var components: [String: String]?
        var componentExecutables: [String: Data]?
        // Optional for pre-0.29 snapshots. Include verified apps with zero components.
        var verifiedOwners: Set<String>?
        var partial: Bool?
        public var includesComponents: Bool { components != nil }
        public var isPartial: Bool { partial == true }

        public enum Change: String, Codable, Sendable {
            case new = "New", changed = "Target changed", firstVerified = "First verified"
            case arguments = "Arguments changed", schedule = "Launch triggers changed"
            case executable = "Executable identity or metadata changed"
        }

        public func change(for item: StartupItem) -> Change? { changes(for: item).first }

        public func changes(for item: StartupItem) -> [Change] {
            guard let target = targets[item.pathKey] else { return [.new] }
            guard target == item.targetKey else { return [.changed] }
            guard let old = facts?[item.pathKey] else { return [.firstVerified] }
            var changes = [Change]()
            if old.arguments != item.arguments { changes.append(.arguments) }
            if old.schedule != item.schedule { changes.append(.schedule) }
            if let current = item.executable {
                if let previous = old.executable {
                    if previous != Self.identity(current) { changes.append(.executable) }
                } else { changes.append(.firstVerified) }
            }
            return changes
        }

        mutating func retainLaunchJobs(_ keys: Set<String>) {
            targets = targets.filter { keys.contains($0.key) }
            facts = facts?.filter { keys.contains($0.key) }
        }

        var validForMonitor: Bool {
            guard let facts, targets.count <= 2_000, facts.count == targets.count, components == nil,
                  componentExecutables == nil, verifiedOwners == nil else { return false }
            return targets.allSatisfy { key, target in
                guard let value = facts[key] else { return false }
                return key.utf8.count == 44 && target.utf8.count == 44 && value.arguments.count == 32 &&
                    value.schedule.count == 32 && (value.executable?.count ?? 32) == 32
            }
        }

        static func identity(_ stamp: Stamp) -> Data {
            let key = "\(stamp.device):\(stamp.inode):\(stamp.birth):\(stamp.birthNanos):\(stamp.time):\(stamp.nanos)"
            return Data(SHA256.hash(data: Data(key.utf8)))
        }
    }

    public var canSaveBaseline: Bool { readable && skipped == 0 && items.count <= 2_000 }

    public func baseline() -> Baseline? {
        guard canSaveBaseline else { return nil }
        var targets: [String: String] = [:]
        var facts = [String: Baseline.Facts]()
        for item in items {
            let key = item.pathKey
            targets[key] = item.targetKey
            facts[key] = .init(arguments: item.arguments, schedule: item.schedule,
                               executable: item.executable.map(Baseline.identity))
        }
        return Baseline(date: .now, targets: targets, facts: facts)
    }
}

private enum StartupError: LocalizedError {
    case unavailable, changed, unconfirmed

    var errorDescription: String? {
        switch self {
        case .unavailable: "Couldn’t read the launch settings."
        case .changed: "The launch agent or its settings changed. Scan again before making changes."
        case .unconfirmed: "Couldn’t confirm the launch setting. Rescan and check Login Items before trying again."
        }
    }
}

public struct StartupItems: Sendable {
    private let home: URL
    private let library: URL
    private let unmanaged: @Sendable () -> Bool
    private let run: @Sendable ([String]) throws -> String
    private var gui: String { "gui/\(getuid())" }

    public init() {
        self.init(home: FileManager.default.homeDirectoryForCurrentUser,
                  library: URL(fileURLWithPath: "/Library", isDirectory: true), unmanaged: {
            guard let status = try? Self.invoke("/usr/bin/profiles", ["status", "-type", "enrollment"]) else {
                return false
            }
            return Self.unmanagedStatus(status)
        }, run: { try Self.invoke("/bin/launchctl", $0) })
    }

    init(home: URL, library: URL, unmanaged: @escaping @Sendable () -> Bool = { true },
         run: @escaping @Sendable ([String]) throws -> String) {
        self.home = home
        self.library = library
        self.unmanaged = unmanaged
        self.run = run
    }

    public func scan() throws -> StartupReport { try scan(monitoring: nil) }

    func scan(monitoring ignored: IgnoreList?) throws -> StartupReport {
        var warnings = [String]()
        var issues = [BackgroundIssue]()
        var emptyFiles = [URL: Stamp]()
        var skipped = 0
        var items = [StartupItem]()
        var incomplete = false
        var readable = true
        let roots: [(StartupItem.Source, URL)] = [
            (.userAgent, home.appending(path: "Library/LaunchAgents")),
            (.sharedAgent, library.appending(path: "LaunchAgents")),
            (.daemon, library.appending(path: "LaunchDaemons"))
        ]
        var domains = [String: [String: Bool]]()
        var queried = Set<String>()
        for (source, root) in roots {
            try Task.checkCancellation()
            if ignored?.contains(root) == true { continue }
            if metadata(root) == nil, errno == ENOENT { continue }
            guard let directory = directoryInfo(root), directory.st_flags & UInt32(SF_DATALESS) == 0,
                  let contents = try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: [])
            else {
                warnings.append("Couldn’t read \(root.path).")
                issues.append(BackgroundIssue(url: root, reason: "Couldn’t safely open this launch folder. Check access and retry."))
                readable = false
                if source != .daemon { incomplete = true }
                continue
            }
            let files = contents.filter { $0.pathExtension.lowercased() == "plist" }
            guard !files.isEmpty else { continue }
            let domain = source == .daemon ? "system" : gui
            if queried.insert(domain).inserted {
                domains[domain] = try? Self.overrides(run(["print-disabled", domain]))
                if domains[domain] == nil {
                    warnings.append("Couldn’t verify \(source == .daemon ? "daemon" : "agent") launch settings.")
                }
            }
            for url in files {
                try Task.checkCancellation()
                do {
                    if ignored?.overlaps(url) == true { continue }
                    switch try read(url, source: source, directory: directory, settings: domains[domain], ignoring: ignored) {
                    case .ignored: continue
                    case .item(let item): items.append(item)
                    case .placeholder(let stamp): emptyFiles[url] = stamp
                    }
                } catch let failure as ReadFailure {
                    issues.append(BackgroundIssue(url: url, reason: failure.rawValue))
                    skipped += 1
                    if source != .daemon { incomplete = true }
                }
            }
        }
        try Task.checkCancellation()
        let labels = Dictionary(grouping: items) { $0.label.lowercased() }
        let hasUserAgents = items.contains { $0.source == .userAgent }
        if incomplete && hasUserAgents {
            warnings.append("Some agents couldn’t be verified. Changes are unavailable until the inventory is complete.")
        }
        let restricted = hasUserAgents && (ignored != nil || !unmanaged())
        if restricted && ignored == nil { warnings.append("This Mac may be managed. Launch settings are read-only.") }
        for i in items.indices where items[i].blocked == nil {
            if restricted || incomplete {
                items[i].blocked = "Read-only"
            } else if labels[items[i].label.lowercased()]?.count != 1 {
                items[i].blocked = "Multiple items use this label."
                items[i].needsReview = true
            }
        }
        try Task.checkCancellation()
        return StartupReport(items: items.sorted { $0.label.localizedStandardCompare($1.label) == .orderedAscending },
                             skipped: skipped, warnings: warnings, issues: issues, emptyFiles: emptyFiles, readable: readable)
    }

    public func setEnabled(_ enabled: Bool, for item: StartupItem) throws {
        guard item.source == .userAgent, item.blocked == nil, item.enabled == !enabled else { throw StartupError.changed }
        let review = try scan()
        guard review.items.contains(item),
              try Self.overrides(run(["print-disabled", gui]))[item.label] == item.override,
              review.emptyFiles.allSatisfy({ url, stamp in
                  directoryInfo(url.deletingLastPathComponent()) != nil && metadata(url).map(Stamp.init) == stamp
              }),
              let parent = directoryInfo(item.url.deletingLastPathComponent()),
              parent.st_uid == getuid(), parent.st_mode & 0o022 == 0,
              let file = metadata(item.url), Stamp(file) == item.stamp, FileItem.eligible(file),
              let program = item.program, executableStamp(program) == item.executable else { throw StartupError.changed }
        try Task.checkCancellation()
        do {
            _ = try run([enabled ? "enable" : "disable", "\(gui)/\(item.label)"])
            guard let current = try scan().items.first(where: { $0.url == item.url }),
                  current.blocked == nil, current.stamp == item.stamp,
                  current.label == item.label, current.executable == item.executable,
                  current.enabled == enabled else { throw StartupError.unconfirmed }
        } catch {
            throw StartupError.unconfirmed
        }
    }

    private func executableStamp(_ program: String) -> Stamp? {
        let roots = [home.path, library.path, "/Applications", "/System", "/usr", "/bin", "/sbin", "/opt/homebrew"]
        guard roots.contains(where: { program.hasPrefix($0 + "/") }), !program.contains("//"),
              URL(fileURLWithPath: program, isDirectory: false).standardizedFileURL.path == program else { return nil }
        let fd = Darwin.open(program, O_EVTONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW_ANY)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_mode & 0o022 == 0,
              info.st_uid == 0 || info.st_uid == getuid(), info.st_flags & UInt32(SF_DATALESS) == 0,
              info.st_mode & 0o111 != 0, FileManager.default.isExecutableFile(atPath: program),
              metadata(URL(fileURLWithPath: program, isDirectory: false)).map(Stamp.init) == Stamp(info)
        else { return nil }
        return Stamp(info)
    }

    private enum ReadFailure: String, Error {
        case unreadable = "Couldn’t read this file. Check access and retry."
        case link = "Symbolic link skipped. Check the owning app’s login settings."
        case unsupported = "Expected a local, regular property list of at most 1 MB."
        case changed = "File changed during the scan. Retry after updates finish."
        case format = "Invalid property list. Review the owning app in Login Items."
        case label = "Missing or invalid launch label. Review the owning app in Login Items."
        case unsafe = "Couldn’t verify ownership or permissions of an empty property list."
    }

    private enum Record {
        case item(StartupItem)
        case placeholder(Stamp)
        case ignored
    }

    private func read(_ url: URL, source: StartupItem.Source, directory: stat, settings: [String: Bool]?,
                      ignoring ignored: IgnoreList?) throws -> Record {
        guard let file = metadata(url) else { throw ReadFailure.unreadable }
        guard file.st_mode & S_IFMT != S_IFLNK else { throw ReadFailure.link }
        guard file.st_mode & S_IFMT == S_IFREG, file.st_size > 0,
              file.st_size <= 1_048_576, file.st_flags & UInt32(SF_DATALESS) == 0 else { throw ReadFailure.unsupported }
        let fd = url.withUnsafeFileSystemRepresentation {
            $0.map { Darwin.open($0, O_RDONLY | O_CLOEXEC | O_NOFOLLOW_ANY | O_NONBLOCK) } ?? -1
        }
        guard fd >= 0 else { throw ReadFailure.unreadable }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var current = stat()
        guard fstat(fd, &current) == 0, Stamp(file) == Stamp(current) else { throw ReadFailure.changed }
        guard let data = try? handle.read(upToCount: Int(file.st_size)) else { throw ReadFailure.unreadable }
        guard data.count == file.st_size, fstat(fd, &current) == 0, Stamp(file) == Stamp(current),
              let end = metadata(url), Stamp(end) == Stamp(file) else { throw ReadFailure.changed }
        guard let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
        else { throw ReadFailure.format }
        // Only an intact empty dictionary has no launch label to conflict with another job.
        if plist.isEmpty {
            let owner = source == .userAgent ? getuid() : 0
            guard file.st_uid == owner, directory.st_uid == owner, file.st_nlink == 1,
                  (file.st_mode | directory.st_mode) & 0o022 == 0,
                  file.st_flags & UInt32(UF_HIDDEN) == 0,
                  let parent = directoryInfo(url.deletingLastPathComponent()), Stamp(parent) == Stamp(directory)
            else { throw ReadFailure.unsafe }
            return .placeholder(Stamp(file))
        }
        guard let label = plist["Label"] as? String, !label.isEmpty, label.utf8.count <= 255,
              label.rangeOfCharacter(from: .controlCharacters) == nil else { throw ReadFailure.label }
        let path = (plist["Program"] ?? (plist["ProgramArguments"] as? [Any])?.first) as? String
        let program = path.flatMap { $0.hasPrefix("/") && $0.rangeOfCharacter(from: .controlCharacters) == nil ? $0 : nil }
        if let ignored, let program, ignored.overlaps(URL(filePath: program, directoryHint: .notDirectory)) {
            return .ignored
        }
        let executable = program.flatMap(executableStamp)
        // Retain only local comparison fingerprints, never the command, parameters or environment.
        func fingerprint(_ fields: Set<String>) throws -> Data {
            let values = plist.filter { fields.contains($0.key) }
            guard let bytes = try? PropertyListSerialization.data(fromPropertyList: values, format: .xml, options: 0)
            else { throw ReadFailure.format }
            return Data(SHA256.hash(data: bytes))
        }
        let arguments = try fingerprint(["Program", "ProgramArguments", "BundleProgram"])
        let schedule = try fingerprint(["StartInterval", "StartCalendarInterval", "RunAtLoad", "KeepAlive",
                                        "WatchPaths", "QueueDirectories", "StartOnMount", "ThrottleInterval", "LaunchEvents"])
        let disabled = plist["Disabled"] ?? false
        let override = settings?[label]
        let enabled = settings == nil || CFGetTypeID(disabled as CFTypeRef) != CFBooleanGetTypeID()
            ? nil : override ?? !(disabled as? Bool ?? false)
        let blocked: String?
        var needsReview = false
        if source != .userAgent {
            blocked = "Managed by the administrator."
        } else if enabled == nil {
            blocked = "Unknown launch setting."
        } else if !FileItem.eligible(file) || directory.st_uid != getuid() || getuid() == 0 || geteuid() != getuid()
                    || (file.st_mode | directory.st_mode) & 0o022 != 0 {
            blocked = "Check ownership and permissions."
            needsReview = true
        } else if executable == nil {
            blocked = "Couldn’t verify the executable."
            needsReview = true
        } else if url.lastPathComponent != label + ".plist"
                    || label.wholeMatch(of: /[a-zA-Z][a-zA-Z0-9-]*(\.[a-zA-Z0-9_-]+)+/) == nil
                    || ["com.apple", "org.diskcove", "system"].contains(where: { label.lowercased() == $0 || label.lowercased().hasPrefix($0 + ".") })
                    || plist["BundleProgram"] != nil || plist["AssociatedBundleIdentifiers"] != nil
                    || plist["UserName"] != nil || plist["GroupName"] != nil {
            blocked = "Manage this item in its app or System Settings."
        } else {
            blocked = nil
        }
        return .item(StartupItem(url: url, label: label, program: program, source: source, enabled: enabled,
                                 blocked: blocked, needsReview: needsReview, stamp: Stamp(file), override: override,
                                 executable: executable, arguments: arguments, schedule: schedule))
    }

    static func unmanagedStatus(_ output: String) -> Bool {
        let lines = output.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
        return lines == ["Enrolled via DEP: No", "MDM enrollment: No"]
    }

    // Reject unexpected output instead of treating an unreadable override as a default.
    static func overrides(_ output: String) throws -> [String: Bool] {
        let lines = output.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        guard lines.first == "disabled services = {", lines.last == "}" else { throw StartupError.unavailable }
        var result = [String: Bool]()
        for line in lines.dropFirst().dropLast() {
            guard let match = line.wholeMatch(of: /"([^"]+)"\s*=>\s*(enabled|disabled)/) else {
                throw StartupError.unavailable
            }
            let label = String(match.1)
            guard result[label] == nil else { throw StartupError.unavailable }
            result[label] = match.2 == "enabled"
        }
        return result
    }

    private static func invoke(_ path: String, _ arguments: [String]) throws -> String {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: path)
        task.arguments = arguments
        task.environment = ["LANG": "en_US.UTF-8", "LC_ALL": "C", "PATH": "/usr/bin:/bin:/usr/sbin:/sbin"]
        task.standardInput = FileHandle.nullDevice
        task.standardError = FileHandle.nullDevice
        let pipe = Pipe()
        task.standardOutput = pipe
        let fd = pipe.fileHandleForReading.fileDescriptor
        guard fcntl(fd, F_SETFL, O_NONBLOCK) >= 0 else { throw StartupError.unavailable }
        try task.run()
        defer { if task.isRunning { task.terminate() } }
        let deadline = ContinuousClock.now + .seconds(10)
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 8192)
        while true {
            try Task.checkCancellation()
            guard ContinuousClock.now < deadline else { throw StartupError.unavailable }
            let running = task.isRunning
            let n = Darwin.read(fd, &buffer, buffer.count)
            if n > 0 {
                guard data.count + n <= 4_194_304 else { throw StartupError.unavailable }
                data.append(contentsOf: buffer.prefix(n))
                continue
            }
            if n < 0 && errno != EAGAIN && errno != EINTR { throw StartupError.unavailable }
            if !running { break }
            Thread.sleep(forTimeInterval: 0.02)
        }
        guard task.terminationReason == .exit, task.terminationStatus == 0,
              let output = String(data: data, encoding: .utf8) else { throw StartupError.unavailable }
        return output
    }
}
