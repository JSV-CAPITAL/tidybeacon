import AppKit
import Security

/// Session-only. Pin the exact process and app, never quit by name or identifier.
public struct CleanupBlocker: Identifiable, Sendable {
    public let id: String
    public let pid: pid_t
    public let name: String
    public var bundleID: String { app.bundleID }
    public var url: URL { app.url }
    private let app: InstalledApp
    private let executable: URL
    private let seal: Data

    public func matches(_ other: Self) -> Bool {
        id == other.id && name == other.name && sameApp(other)
    }

    private func sameApp(_ other: Self) -> Bool {
        app.sameInstallation(as: other.app) && executable == other.executable && seal == other.seal
    }

    static func capture(pid: pid_t, checked: Date) -> Self? {
        guard pid != getpid(), let sample = AppUsage.read(pid: pid),
              let running = NSRunningApplication(processIdentifier: pid),
              running.activationPolicy == .regular, running.isFinishedLaunching, !running.isTerminated,
              let label = running.localizedName, let url = running.bundleURL, !url.lastPathComponent.hasPrefix("."),
              let binary = running.executableURL, ProcessReport.path(pid) == binary.path,
              AppUsage.allowsQuit(bundleID: running.bundleIdentifier, location: url),
              let app = Applications().inspect(url), app.bundleID == running.bundleIdentifier,
              let seal = installationSeal(app, executable: binary),
              liveSeal(pid) == seal,
              NSRunningApplication.runningApplications(withBundleIdentifier: app.bundleID) == [running],
              let live = AppUsage.read(pid: pid),
              let name = FileUseChecks.blockingName(label, sample: sample, live: live, checked: checked)
        else { return nil }
        return Self(id: sample.instance, pid: pid, name: name, app: app, executable: binary, seal: seal)
    }

    // Verify the entire local seal, including nested code. A local ad hoc signature
    // pins a build, not a publisher, so only accept one installed by this user.
    static func installationSeal(_ app: InstalledApp, executable: URL,
                                 applications: Applications = Applications()) -> Data? {
        let contents = app.url.appending(path: "Contents")
        let macOS = contents.appending(path: "MacOS")
        guard executable.deletingLastPathComponent().path == macOS.path,
              let binary = metadata(executable), binary.st_nlink == 1, Stamp(binary) == app.executableStamp,
              let plist = metadata(contents.appending(path: "Info.plist")), plist.st_nlink == 1,
              let bundle = directoryInfo(app.url), let folder = directoryInfo(contents),
              let bin = directoryInfo(macOS), let root = directoryInfo(app.url.deletingLastPathComponent()),
              applications.stillInstalled(app) else { return nil }
        let parts = [bundle, folder, bin, binary, plist]
        guard ([root] + parts).allSatisfy({ ($0.st_uid == 0 || $0.st_uid == getuid())
            && $0.st_mode & 0o002 == 0 && $0.st_dev == root.st_dev }),
              let check = try? AppIntegrity().check(app, in: applications),
              check.status == .verified || (check.status == .adHoc && parts.allSatisfy { $0.st_uid == getuid() })
        else { return nil }
        var code: SecStaticCode?
        guard SecStaticCodeCreateWithPath(app.url as CFURL, [], &code) == errSecSuccess, let code,
              let seal = signature(code), applications.stillInstalled(app) else { return nil }
        return seal
    }

    private static func signature(_ code: SecStaticCode) -> Data? {
        var info: CFDictionary?
        guard SecCodeCopySigningInformation(code, [], &info) == errSecSuccess,
              let fields = info as? [String: Any],
              let seal = fields[kSecCodeInfoUnique as String] as? Data, !seal.isEmpty else { return nil }
        return seal
    }

    private static func liveSeal(_ pid: pid_t) -> Data? {
        let attributes = [kSecGuestAttributePid as String: pid] as CFDictionary
        var guest: SecCode?
        var code: SecStaticCode?
        guard SecCodeCopyGuestWithAttributes(nil, attributes, [], &guest) == errSecSuccess, let guest,
              SecCodeCheckValidity(guest, .noNetworkAccess, nil) == errSecSuccess,
              SecCodeCopyStaticCode(guest, [], &code) == errSecSuccess, let code else { return nil }
        return signature(code)
    }

    /// A normal quit only. Removing this app requires a separate review and confirmation.
    public static func uninstallTarget(for app: InstalledApp, ignoring ignored: IgnoreList) -> Self? {
        guard app.removed == nil, app.blocked == nil, !ignored.overlaps(app.url),
              let candidate = NSRunningApplication.runningApplications(withBundleIdentifier: app.bundleID).first,
              candidate.bundleURL == app.url, let target = capture(pid: candidate.processIdentifier, checked: .now),
              target.app.sameInstallation(as: app), app.bundle?.isCurrent() == true else { return nil }
        return target
    }

    public func quitForUninstall(_ reviewed: InstalledApp, ignoring ignored: IgnoreList, approved: Bool) async -> Bool {
        guard approved, reviewed.removed == nil, reviewed.blocked == nil, !ignored.overlaps(reviewed.url),
              app.sameInstallation(as: reviewed), reviewed.bundle?.isCurrent() == true else { return false }
        return await quit(approved: approved) != nil
    }

    /// The caller must first re-probe the reviewed item and match its sole holder.
    public func quit(approved: Bool) async -> Receipt? {
        guard approved, (try? FileUseChecks.checkCancellation()) != nil,
              let running = NSRunningApplication(processIdentifier: pid),
              let current = Self.capture(pid: pid, checked: .now), matches(current),
              running.processIdentifier == pid, !running.isTerminated,
              (try? FileUseChecks.checkCancellation()) != nil,
              running.terminate() else { return nil }
        // Once requested, finish observing the response even if cleanup was cancelled.
        return await Task {
            let deadline = ContinuousClock.now + .seconds(10)
            while !running.isTerminated {
                guard ContinuousClock.now < deadline else { return nil as Receipt? }
                try? await Task.sleep(for: .milliseconds(100))
            }
            return Receipt(self)
        }.value
    }

    public actor Receipt {
        private var target: CleanupBlocker?
        fileprivate init(_ target: CleanupBlocker) { self.target = target }

        /// Single use. Call even when the subsequent cleanup failed or was cancelled.
        public func reopen() async -> Bool {
            guard let target else { return false }
            self.target = nil
            return await Task.detached { await target.restore() }.value
        }
    }

    private func restore() async -> Bool {
        guard Self.installationSeal(app, executable: executable) == seal else { return false }
        func peers() -> [NSRunningApplication] {
            NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
        }
        if peers().isEmpty {
            // Launch Services can inherit the caller's environment even when
            // OpenConfiguration.environment is set. Pass only a fixed PATH to open.
            let launch = Process()
            launch.executableURL = URL(fileURLWithPath: "/usr/bin/open")
            launch.arguments = ["-g", url.path]
            launch.currentDirectoryURL = URL(fileURLWithPath: "/")
            launch.environment = ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin"]
            launch.standardInput = FileHandle.nullDevice
            launch.standardOutput = FileHandle.nullDevice
            launch.standardError = FileHandle.nullDevice
            do { try launch.run() } catch { return false }
        }
        let deadline = ContinuousClock.now + .seconds(10)
        while ContinuousClock.now < deadline {
            if let peer = peers().first, peer.isFinishedLaunching {
                guard let current = Self.capture(pid: peer.processIdentifier, checked: .now) else { return false }
                return current.id != id && sameApp(current)
            }
            try? await Task.sleep(for: .milliseconds(100))
        }
        return false
    }
}
