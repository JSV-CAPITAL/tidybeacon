import AppKit
@testable import CoveCore

/// A no-window foreground app holding one harmless file, and a separate probe.
@main @MainActor
final class Holder: NSObject, NSApplicationDelegate {
    enum Failure: Error { case scope, holder, ambiguous, approval, refusal, quit, busy, reopen, stale, changed }
    private var handle: FileHandle?
    private var home = URL(fileURLWithPath: "/")

    static func main() {
        do { try run() } catch {
            print("Holder setup failed", error)
            exit(2)
        }
    }

    static func run() throws {
        let app = NSApplication.shared
        let env = ProcessInfo.processInfo.environment
        let probe = env["HOLDER_ID"]
        let directory = probe == nil ? Bundle.main.bundleURL.deletingLastPathComponent().deletingLastPathComponent()
                                     : FileManager.default.homeDirectoryForCurrentUser
        let run = directory.deletingLastPathComponent().deletingLastPathComponent()
        guard run.path.contains("/.codex/runs/"), directory.deletingLastPathComponent().lastPathComponent == "tmp",
              FileManager.default.fileExists(atPath: run.appending(path: ".harness-run.json").path),
              directory.resolvingSymlinksInPath().path == directory.path,
              let id = try? String(contentsOf: directory.appending(path: "identity"), encoding: .utf8),
              id.hasPrefix("org.tidybeacon.holder."), id == (probe ?? Bundle.main.bundleIdentifier)
        else { throw Failure.scope }
        let delegate = Holder()
        delegate.home = directory
        if probe != nil {
            guard directory.path == env["HOME"], let pid = pid_t(CommandLine.arguments.last ?? "") else {
                throw Failure.scope
            }
            app.setActivationPolicy(.accessory)
            Task {
                do {
                    if env["CHECK_UNINSTALL"] == "1" {
                        try await checkUninstall(directory, id: id, pid: pid)
                    } else {
                        try await exercise(directory, id: id, pid: pid)
                    }
                    exit(0)
                } catch {
                    print("Blocker check failed", error)
                    exit(1)
                }
            }
        } else {
            app.setActivationPolicy(.regular)
            delegate.handle = try FileHandle(forReadingFrom: directory.appending(path: "sample"))
            app.delegate = delegate
        }
        withExtendedLifetime(delegate) { app.run() }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        Task {
            do {
                let deadline = ContinuousClock.now + .seconds(200)
                while !NSRunningApplication.current.isFinishedLaunching {
                    guard ContinuousClock.now < deadline else { exit(2) }
                    try await Task.sleep(for: .milliseconds(100))
                }
                try Data().write(to: home.appending(path: "ready-\(getpid())"))
                while !FileManager.default.fileExists(atPath: home.appending(path: "stop").path) {
                    guard ContinuousClock.now < deadline else { exit(2) }
                    try await Task.sleep(for: .milliseconds(100))
                }
            } catch {
                print("Fixture setup failed", error)
                exit(2)
            }
            exit(0)
        }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if FileManager.default.fileExists(atPath: home.appending(path: "refuse").path) {
            try? Data().write(to: home.appending(path: "refused"))
            return .terminateCancel
        }
        return .terminateNow
    }

    nonisolated static func checkUninstall(_ home: URL, id: String, pid: pid_t) async throws {
        let apps = Applications(home: home, applications: home.appending(path: "Shared"))
        let bundle = home.appending(path: "Applications/FixtureHolder.app", directoryHint: .isDirectory)
        let refusal = home.appending(path: "refused")
        let fm = FileManager.default
        guard let copy = try apps.scan().apps.first(where: { $0.url == bundle && $0.bundleID == id }),
              let reviewed = try apps.managerReviews([copy], ignoring: .init()).first,
              reviewed.readiness(isRunning: { $0 == id }) == .running,
              let target = CleanupBlocker.uninstallTarget(for: reviewed, ignoring: .init()),
              target.pid == pid, target.url == bundle, target.bundleID == id else { throw Failure.holder }
        guard await !target.quitForUninstall(reviewed, ignoring: .init(), approved: false),
              !fm.fileExists(atPath: refusal.path) else { throw Failure.approval }
        guard await !target.quitForUninstall(reviewed, ignoring: .init(), approved: true),
              fm.fileExists(atPath: refusal.path) else { throw Failure.refusal }
        try fm.removeItem(at: home.appending(path: "refuse"))
        guard let fresh = CleanupBlocker.uninstallTarget(for: reviewed, ignoring: .init()),
              fresh.matches(target), await fresh.quitForUninstall(reviewed, ignoring: .init(), approved: true),
              await !target.quitForUninstall(reviewed, ignoring: .init(), approved: true),
              apps.stillInstalled(reviewed) else { throw Failure.quit }
        print("Uninstall quit required consent, respected refusal, quit normally and left the reviewed app in place.")
    }

    nonisolated static func exercise(_ home: URL, id: String, pid: pid_t) async throws {
        let file = home.appending(path: "sample")
        let app = home.appending(path: "Applications/FixtureHolder.app")
        let fm = FileManager.default
        func holder() throws -> CleanupBlocker? {
            let result = try FileUseChecks.blocker(at: file, regularFile: true)
            if let result, result.bundleID != id || result.url.path != app.path { throw Failure.scope }
            return result
        }
        guard let initial = try holder(), initial.pid == pid else { throw Failure.holder }
        let second = try FileHandle(forReadingFrom: file)
        do {
            _ = try holder()
            throw Failure.ambiguous
        } catch FileUseFailure.inUse {}
        try second.close()
        let stopped = await FileUseChecks.$current.withValue(FileUseChecks(shouldStop: { true })) {
            await initial.quit(approved: true)
        }
        guard stopped == nil, await initial.quit(approved: false) == nil,
              !fm.fileExists(atPath: home.appending(path: "refused").path) else { throw Failure.approval }
        guard let current = try holder(), initial.matches(current), await current.quit(approved: true) == nil,
              fm.fileExists(atPath: home.appending(path: "refused").path) else { throw Failure.refusal }
        print("Refused ambiguous holders, stopped and unapproved requests. App declined a normal quit.")
        try fm.removeItem(at: home.appending(path: "refuse"))
        guard let fresh = try holder(), initial.matches(fresh),
              let receipt = await fresh.quit(approved: true) else { throw Failure.quit }
        guard try holder() == nil else { throw Failure.busy }
        let restored = await Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return await receipt.reopen()
        }.value
        let peers = NSRunningApplication.runningApplications(withBundleIdentifier: id)
        print("Reopen result", restored, "peer PIDs", peers.map(\.processIdentifier),
              "ready signals", try fm.contentsOfDirectory(atPath: home.path).filter { $0.hasPrefix("ready-") })
        guard restored, await receipt.reopen() == false,
              let reopened = try holder(), !initial.matches(reopened) else { throw Failure.reopen }
        guard await initial.quit(approved: true) == nil else { throw Failure.stale }
        print("Graceful quit, idle recheck, reopen after cancellation and stale approval rejection passed.")
        guard let latest = try holder(), reopened.matches(latest),
              let last = await latest.quit(approved: true) else { throw Failure.quit }
        try Data("changed".utf8).write(to: app.appending(path: "Contents/Info.plist"), options: .atomic)
        guard await last.reopen() == false, try holder() == nil else { throw Failure.changed }
        print("Reopen refused the changed disposable installation.")
    }
}
