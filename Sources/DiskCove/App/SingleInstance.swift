import AppKit
import CoveCore

@MainActor
enum SingleInstance {
    private static let identifier = Bundle.main.bundleIdentifier ?? "org.diskcove.app"
    static let reopen = Notification.Name(identifier + ".showDashboard")

    // Only verified bundle peers with a lower numeric build can be asked to quit.
    static func isOlder(_ app: NSRunningApplication) -> Bool? {
        guard app.bundleIdentifier == identifier, app.processIdentifier != getpid(), !app.isTerminated,
              let url = app.bundleURL, url.pathExtension == "app", let bundle = Bundle(url: url),
              bundle.bundleIdentifier == identifier, let executable = app.executableURL,
              executable.path == bundle.executableURL?.path,
              ["TidyBeacon", "DiskCove"].contains(executable.lastPathComponent),
              let remote = bundle.infoDictionary?["CFBundleVersion"] as? String, let other = Int(remote),
              let local = Bundle.main.infoDictionary?["CFBundleVersion"] as? String, let own = Int(local)
        else { return nil }
        return other < own
    }

    static func claim() throws -> InstanceLock? {
        let url = FileManager.default.homeDirectoryForCurrentUser
            .appending(path: "Library/Application Support/\(identifier).instance.lock")
        var lock: InstanceLock?
        var requested = Set<NSRunningApplication>()
        let deadline = ContinuousClock.now + .seconds(4)
        while true {
            if lock == nil { lock = try InstanceLock(at: url) }
            var older = [NSRunningApplication]()
            for app in NSRunningApplication.runningApplications(withBundleIdentifier: identifier) {
                // A headless relaunch supervisor can still be registered as our bundle by macOS.
                // It never owns the session lock. Only skip our direct parent after acquiring it.
                if lock != nil, app.processIdentifier == getppid(),
                   ProcessInfo.processInfo.environment["TIDYBEACON_LAUNCH"].flatMap(UUID.init(uuidString:)) != nil,
                   Bundle.main.object(forInfoDictionaryKey: "TBUpdateTeam") != nil { continue }
                guard app.isFinishedLaunching, let retire = isOlder(app) else { continue }
                if !retire {
                    activate(app)
                    return nil
                }
                older.append(app)
            }
            if older.isEmpty, let lock { return lock }
            for app in older where requested.insert(app).inserted {
                _ = app.terminate()
            }
            if ContinuousClock.now >= deadline {
                if let busy = older.first { activate(busy) }
                return nil
            }
            // NSRunningApplication state changes are delivered through the main run loop.
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        }
    }

    private static func activate(_ app: NSRunningApplication) {
        DistributedNotificationCenter.default().postNotificationName(
            reopen, object: String(app.processIdentifier), userInfo: nil, deliverImmediately: true
        )
        _ = app.activate(options: [.activateAllWindows])
    }
}
