import Darwin
import Foundation

public struct BrewReport: Sendable {
    public let updates: [BrewUpdate]
    public let skipped: Int
    var blocks: [URL: String] = [:]
}

public struct BrewUpdate: Identifiable, Equatable, Sendable {
    public var id: String { token }
    public var name: String { appURL.deletingPathExtension().lastPathComponent }
    public var token: String { source.token }
    public var installed: String { source.version }
    public var appURL: URL { source.appURL }
    public var bundleID: String { source.bundleID }
    public let latest: String
    public let requirements: String
    fileprivate let sha: String
    fileprivate let source: BrewInstall
}

private struct BrewInstall: Equatable, Sendable {
    let token: String
    let version: String
    let appURL: URL
    let bundleID: String
    let receipt: Stamp
    let definition: Stamp
    let bundle: Stamp
    let plist: Stamp
}

enum BrewError: LocalizedError {
    case unavailable, configuration, failed, changed, running, unconfirmed

    var errorDescription: String? {
        switch self {
        case .unavailable: "A standard local Homebrew installation is required."
        case .configuration: "Homebrew has a custom environment file. Manage updates in Homebrew."
        case .failed: "Homebrew couldn’t verify the cask list. Check your Homebrew installation and try again."
        case .changed: "The app, receipt or update changed. Check for updates again."
        case .running: "Quit this app before updating it."
        case .unconfirmed: "Homebrew didn’t confirm the reviewed version. Check the app and Homebrew before retrying."
        }
    }
}

public struct BrewUpdates: Sendable {
    private let prefix: URL
    private let applications: URL
    private let run: @Sendable ([String]) throws -> Data
    public let available: Bool

    public init() {
        let roots = ["/opt/homebrew", "/usr/local"].map { URL(fileURLWithPath: $0, isDirectory: true) }
        let root = roots.first { Self.executable(in: $0) != nil }
        prefix = root ?? roots[0]
        applications = URL(fileURLWithPath: "/Applications", isDirectory: true)
        available = root != nil
        run = { arguments in
            guard let root, let executable = Self.executable(in: root) else { throw BrewError.unavailable }
            return try Self.invoke(executable, prefix: root, arguments: arguments)
        }
    }

    init(prefix: URL, applications: URL, run: @escaping @Sendable ([String]) throws -> Data) {
        self.prefix = prefix
        self.applications = applications
        self.run = run
        available = true
    }

    private var room: URL { prefix.appending(path: "Caskroom", directoryHint: .isDirectory) }

    public func scan() throws -> BrewReport {
        let local = try localInstallations()
        return try check(local.items, skipped: local.skipped)
    }

    // App Manager may read receipts, but must never run brew or check for updates.
    func receiptPaths() throws -> Set<URL> {
        Set(try localInstallations().items.map(\.appURL))
    }

    private func localInstallations() throws -> (items: [BrewInstall], skipped: Int) {
        guard available else { throw BrewError.unavailable }
        try Task.checkCancellation()
        if metadata(room) == nil && errno == ENOENT { return ([], 0) }
        guard directoryInfo(room) != nil,
              let names = try? FileManager.default.contentsOfDirectory(atPath: room.path)
        else { throw BrewError.failed }
        let tokens = names.filter { !$0.hasPrefix(".") }
        let installed = try tokens.compactMap { token in
            try Task.checkCancellation()
            return installation(token)
        }
        try Task.checkCancellation()
        return (installed, tokens.count - installed.count)
    }

    public func upgrade(_ update: BrewUpdate, isRunning: @Sendable (URL) -> Bool) throws {
        try Task.checkCancellation()
        guard installation(update.token) == update.source,
              try check([update.source], skipped: 0).updates == [update] else { throw BrewError.changed }
        guard !isRunning(update.appURL) else { throw BrewError.running }
        try Task.checkCancellation()
        guard installation(update.token) == update.source else { throw BrewError.changed }
        try Task.checkCancellation()
        // Once installation starts, cancellation cannot safely roll it back.
        do {
            _ = try run(["upgrade", "--cask", "--no-quit", "--require-sha", "--skip-cask-deps",
                         "homebrew/cask/" + update.token])
        } catch { throw BrewError.unconfirmed }
        guard let result = installation(update.token), result.version == update.latest,
              result.bundleID == update.bundleID, result.appURL == update.appURL else {
            throw BrewError.unconfirmed
        }
    }

    private func check(_ installed: [BrewInstall], skipped: Int) throws -> BrewReport {
        guard !installed.isEmpty else { return BrewReport(updates: [], skipped: skipped) }
        let sources = Dictionary(uniqueKeysWithValues: installed.map { ($0.token, $0) })
        let rows = try casks("outdated", tokens: sources.keys.sorted())
        var updates: [BrewUpdate] = []
        var seen = Set<String>()
        var candidates: [String: String] = [:]
        var blocks: [URL: String] = [:]
        for row in rows {
            guard let token = row["name"] as? String, let item = sources[token],
                  seen.insert(token).inserted else { throw BrewError.failed }
            if row["pinned"] as? Bool == true {
                blocks[item.appURL] = "Homebrew has pinned this app. Review the pin before updating."
            }
            guard row["pinned"] as? Bool == false,
                  row["installed_versions"] as? [String] == [item.version],
                  let next = row["current_version"] as? String, let latest = Self.release(next),
                  let current = Self.release(item.version), latest > current else { continue }
            candidates[token] = next
        }
        let details = try casks("info", tokens: candidates.keys.sorted())
        seen.removeAll()
        for info in details {
            guard let token = info["token"] as? String, let item = sources[token],
                  let next = candidates[token], seen.insert(token).inserted else { throw BrewError.failed }
            if info["auto_updates"] as? Bool == true {
                blocks[item.appURL] = "Homebrew identifies this app as self-updating. Use its own update menu."
            } else if let rules = info["depends_on"] as? [String: Any], Self.compatibleRequirements(rules) == nil {
                blocks[item.appURL] = "The Homebrew requirements are unsupported or incompatible with this Mac. Check requirements before updating."
            } else {
                blocks[item.appURL] = "Homebrew couldn’t verify a simple, unpinned package matching this installation."
            }
            guard info["tap"] as? String == "homebrew/cask", info["pinned"] as? Bool == false,
                  info["disabled"] as? Bool == false, info["deprecated"] as? Bool != true,
                  info["auto_updates"] as? Bool != true, info["installed"] as? String == item.version,
                  info["version"] as? String == next, let sha = info["sha256"] as? String,
                  sha.wholeMatch(of: /[a-fA-F0-9]{64}/) != nil,
                  let dependencies = info["depends_on"] as? [String: Any],
                  let requirements = Self.compatibleRequirements(dependencies),
                  appURL(info["artifacts"]) == item.appURL else { continue }
            blocks.removeValue(forKey: item.appURL)
            updates.append(BrewUpdate(latest: next, requirements: requirements, sha: sha, source: item))
        }
        guard seen.count == candidates.count else { throw BrewError.failed }
        return BrewReport(updates: updates, skipped: skipped + rows.count - updates.count, blocks: blocks)
    }

    // Only reviewed cask requirements can enter the queue. Re-evaluate them at install time.
    static func compatibleRequirements(_ dependencies: [String: Any],
                                       os: OperatingSystemVersion = ProcessInfo.processInfo.operatingSystemVersion) -> String? {
        guard dependencies.keys.allSatisfy({ ["macos", "arch"].contains($0) }) else { return nil }
        var details = [String]()
        if let value = dependencies["macos"], (value as? [String: Any])?.isEmpty != true {
            guard let rule = value as? [String: [String]], rule.count == 1,
                  let minimum = rule[">="], minimum.count == 1, let version = minimum.first,
                  let required = AppVersion(version), let system = AppVersion("\(os.majorVersion).\(os.minorVersion).\(os.patchVersion)"),
                  system >= required else { return nil }
            details.append("macOS \(version) or later")
        }
        if let value = dependencies["arch"] {
            #if arch(arm64)
            let architecture = "arm"
            #else
            let architecture = "intel"
            #endif
            guard let targets = value as? [[String: Any]], targets.count <= 2,
                  targets.allSatisfy({ $0.count == 2 && $0["bits"] as? Int == 64 &&
                      ["arm", "intel"].contains($0["type"] as? String ?? "") }),
                  targets.contains(where: { $0["type"] as? String == architecture }) else { return nil }
            details.append(architecture == "arm" ? "Apple silicon" : "Intel")
        }
        return details.isEmpty ? "No additional cask requirements listed" : details.joined(separator: " · ")
    }

    private func casks(_ command: String, tokens: [String]) throws -> [[String: Any]] {
        try Task.checkCancellation()
        guard !tokens.isEmpty else { return [] } // Unqualified brew commands could load third-party taps.
        let data = try run([command, "--cask", "--json=v2"] + tokens.map { "homebrew/cask/" + $0 })
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let rows = json["casks"] as? [[String: Any]] else { throw BrewError.failed }
        return rows
    }

    private static func release(_ version: String) -> AppVersion? {
        guard version.utf8.count <= 128, version.wholeMatch(of: /[0-9.]+(,[0-9]+(\.[0-9]+)*)?/) != nil else { return nil }
        return AppVersion(String(version.prefix { $0 != "," }))
    }

    // Only simple app bundles qualify. A zap stanza is never invoked by upgrade.
    private func appURL(_ artifacts: Any?) -> URL? {
        guard let entries = artifacts as? [[String: Any]] else { return nil }
        var result: URL?
        for entry in entries {
            if entry.count == 1 && entry["zap"] != nil { continue }
            guard result == nil, entry.keys.allSatisfy({ ["app", "target"].contains($0) }),
                  let files = entry["app"] as? [String], files.count == 1, let name = files.first,
                  name.hasSuffix(".app"), !name.hasPrefix("."), !name.contains("/"),
                  name.rangeOfCharacter(from: .controlCharacters) == nil else { return nil }
            let url = applications.appending(component: name, directoryHint: .isDirectory)
            if entry["target"] != nil && entry["target"] as? String != url.path { return nil }
            result = url
        }
        return result
    }

    private func readRecord(_ url: URL) -> ([String: Any], Stamp)? {
        guard let file = FileItem.capture(url), file.size <= 1_048_576,
              let data = try? Duplicates.withFile(file, { handle, _ in try handle.read(upToCount: Int(file.size)) }),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let current = metadata(url), file.matches(current) else { return nil }
        return (json, Stamp(current))
    }

    private func installation(_ token: String) -> BrewInstall? {
        guard token.wholeMatch(of: /[a-z0-9][a-z0-9+@._-]{0,127}/) != nil else { return nil }
        let base = room.appending(component: token, directoryHint: .isDirectory)
        let records = base.appending(path: ".metadata")
        guard let (json, receipt) = readRecord(records.appending(path: "INSTALL_RECEIPT.json")),
              let source = json["source"] as? [String: Any], source["tap"] as? String == "homebrew/cask",
              json["uninstall_flight_blocks"] as? Bool == false,
              let app = appURL(json["uninstall_artifacts"]), let bundle = directoryInfo(app),
              let version = source["version"] as? String, let expected = Self.release(version),
              let (plist, stamp) = try? Applications().readPlist(app),
              let bundleID = plist["CFBundleIdentifier"] as? String,
              bundleID.wholeMatch(of: /[A-Za-z0-9-]+(\.[A-Za-z0-9-]+)+/) != nil,
              !bundleID.lowercased().hasPrefix("com.apple."), !["com.apple", "org.diskcove.app"].contains(bundleID.lowercased()),
              metadata(app.appending(path: "Contents/_MASReceipt")) == nil && errno == ENOENT,
              let short = plist["CFBundleShortVersionString"] as? String, AppVersion(short) == expected
        else { return nil }
        let link = base.appending(path: version).appending(component: app.lastPathComponent, directoryHint: .notDirectory)
        // Homebrew searches timestamps across all versions. Reject ambiguous or legacy definitions.
        let definitions = records.appending(path: version)
        guard directoryInfo(link.deletingLastPathComponent()) != nil,
              (try? FileManager.default.destinationOfSymbolicLink(atPath: link.path)) == app.path,
              let entries = try? FileManager.default.contentsOfDirectory(atPath: records.path),
              entries.allSatisfy({ name in
                  if name == version || name.hasPrefix(".") { return true }
                  guard let info = metadata(records.appending(component: name)) else { return false }
                  return info.st_mode & S_IFMT == S_IFREG
              }),
              directoryInfo(definitions) != nil,
              let latest = try? FileManager.default.contentsOfDirectory(atPath: definitions.path).max(),
              latest.wholeMatch(of: /[0-9]{14}\.[0-9]{3}/) != nil,
              let (saved, definition) = readRecord(definitions.appending(path: "\(latest)/Casks/\(token).json")),
              saved.keys.allSatisfy({ ["url_specs", "version", "artifacts"].contains($0) }),
              saved["version"] == nil || saved["version"] as? String == version,
              saved["artifacts"] == nil || appURL(saved["artifacts"]) == app else { return nil }
        return BrewInstall(token: token, version: version, appURL: app, bundleID: bundleID,
                           receipt: receipt, definition: definition, bundle: Stamp(bundle), plist: stamp)
    }

    private static func executable(in prefix: URL) -> URL? {
        let command = prefix.appending(path: "bin/brew")
        let resolved = command.resolvingSymlinksInPath()
        guard resolved.path == command.path || resolved.path == "/usr/local/Homebrew/bin/brew" && prefix.path == "/usr/local",
              let info = metadata(resolved), info.st_mode & S_IFMT == S_IFREG, info.st_mode & 0o002 == 0,
              info.st_uid == getuid() || info.st_uid == 0, FileManager.default.isExecutableFile(atPath: command.path)
        else { return nil }
        return command
    }

    private static func invoke(_ executable: URL, prefix: URL, arguments: [String]) throws -> Data {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        // brew.env can override even explicitly supplied no-sudo and update policy.
        guard !["/etc/homebrew/brew.env", prefix.path + "/etc/homebrew/brew.env", home + "/.homebrew/brew.env"]
            .contains(where: FileManager.default.fileExists(atPath:)) else { throw BrewError.configuration }
        let task = Process()
        let upgrading = arguments.first == "upgrade"
        let checking = arguments.first == "outdated"
        let pipe = Pipe()
        let fd = pipe.fileHandleForReading.fileDescriptor
        guard fcntl(fd, F_SETFL, O_NONBLOCK) >= 0 else { throw BrewError.failed }
        task.executableURL = executable
        task.currentDirectoryURL = prefix
        task.arguments = arguments
        var env = [
            "HOME": home, "USER": NSUserName(), "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
            "HOMEBREW_TEMP": FileManager.default.temporaryDirectory.path, "LANG": "en_US.UTF-8",
            "HOMEBREW_NO_AUTO_UPDATE": "1", "HOMEBREW_NO_ANALYTICS": "1", "HOMEBREW_NO_SUDO": "1",
            "HOMEBREW_NO_INSTALL_CLEANUP": "1", "HOMEBREW_NO_INSTALLED_DEPENDENTS_CHECK": "1",
            "HOMEBREW_NO_UPGRADE_AUTO_UPDATES_CASKS": "1", "HOMEBREW_NO_UPGRADE_QUIT_CASKS": "1"
        ]
        if checking { env["HOMEBREW_FORCE_API_AUTO_UPDATE"] = "1" }
        task.environment = env
        task.standardInput = FileHandle.nullDevice
        if upgrading { task.standardOutput = FileHandle.nullDevice } else { task.standardOutput = pipe }
        task.standardError = FileHandle.nullDevice
        do { try task.run() } catch { throw BrewError.failed }
        defer { if task.isRunning { task.terminate() } }
        let deadline = ContinuousClock.now + .seconds(upgrading ? 900 : 90)
        var data = Data()
        var bytes = [UInt8](repeating: 0, count: 32_768)
        while true {
            if !upgrading { try Task.checkCancellation() }
            guard ContinuousClock.now < deadline else { throw BrewError.failed }
            let running = task.isRunning
            let n = upgrading ? 0 : read(fd, &bytes, bytes.count)
            if n > 0 {
                guard data.count + n <= 16_777_216 else { throw BrewError.failed }
                data.append(contentsOf: bytes.prefix(n))
                continue
            }
            if n < 0 && errno != EAGAIN && errno != EINTR { throw BrewError.failed }
            if !running { break }
            Thread.sleep(forTimeInterval: 0.05)
        }
        // Homebrew reports exit 1 when named casks are outdated.
        guard task.terminationReason == .exit else { throw BrewError.failed }
        if task.terminationStatus != 0 {
            guard checking, task.terminationStatus == 1,
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let rows = json["casks"] as? [[String: Any]], !rows.isEmpty else { throw BrewError.failed }
        }
        return data
    }
}
