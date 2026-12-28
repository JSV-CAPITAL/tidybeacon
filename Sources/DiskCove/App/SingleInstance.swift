import AppKit
import CoveCore

@MainActor
enum SingleInstance {
    private static let identifier = Bundle.main.bundleIdentifier ?? "org.diskcove.app"
    static let reopen = Notification.Name(identifier + ".showDashboard")
    private static let declined = Notification.Name(identifier + ".handoffDeclined")
    static var diagnostic: (String) -> Void = { _ in }
    private static var started = ContinuousClock.now
    private static var ready = false

    static func dashboardReady() {
        guard !ready else { return }
        ready = true
        diagnostic("Dashboard ready after \(started.duration(to: .now).components.seconds) s")
    }

    static func declineHandoff() {
        DistributedNotificationCenter.default().postNotificationName(
            declined, object: String(getpid()), userInfo: nil, deliverImmediately: true
        )
    }

    @MainActor private final class Wait: NSObject {
        var refusals = Set<String>()
        var panel: NSPanel?
        private var prompt: CFUserNotification?

        @objc func refused(_ notification: Notification) {
            if let pid = notification.object as? String { refusals.insert(pid) }
        }

        // A modal AppKit loop before SwiftUI starts can leave the new copy without a dashboard.
        func ask() {
            if let prompt { CFUserNotificationCancel(prompt) }
            let fields: [String: String] = [
                kCFUserNotificationAlertHeaderKey as String: "Opening TidyBeacon",
                kCFUserNotificationAlertMessageKey as String: "The previous session is still busy. Finish any work there. TidyBeacon will open when that session closes.",
                kCFUserNotificationDefaultButtonTitleKey as String: "Keep Waiting",
                kCFUserNotificationAlternateButtonTitleKey as String: "Cancel Launch"
            ]
            prompt = CFUserNotificationCreate(nil, 30, kCFUserNotificationNoteAlertLevel, nil, fields as CFDictionary)
            if prompt == nil { diagnostic("Wait prompt unavailable") }
        }

        func cancelled() -> Bool {
            guard let prompt else { return false }
            var response: CFOptionFlags = 0
            guard CFUserNotificationReceiveResponse(prompt, 0.001, &response) == 0 else { return false }
            self.prompt = nil
            return response == kCFUserNotificationAlternateResponse
        }

        func dismiss() {
            if let prompt { CFUserNotificationCancel(prompt) }
            panel?.orderOut(nil)
        }

        func show() {
            guard panel == nil else { return }
            _ = NSApplication.shared
            let window = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 390, height: 86),
                                 styleMask: [.titled, .nonactivatingPanel], backing: .buffered, defer: false)
            window.title = "Opening TidyBeacon"
            window.hidesOnDeactivate = false
            window.isFloatingPanel = true
            window.isReleasedWhenClosed = false
            let progress = NSProgressIndicator(frame: NSRect(x: 20, y: 28, width: 30, height: 30))
            progress.style = .spinning
            progress.startAnimation(nil)
            let text = NSTextField(wrappingLabelWithString: "Waiting for the previous session to finish safely. TidyBeacon will open when it closes.")
            text.frame = NSRect(x: 65, y: 14, width: 308, height: 52)
            window.contentView?.addSubview(progress)
            window.contentView?.addSubview(text)
            window.center()
            window.orderFrontRegardless()
            window.displayIfNeeded()
            panel = window
            diagnostic("Waiting for previous session")
        }
    }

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
        started = .now
        diagnostic("Launch requested")
        let wait = Wait()
        let center = DistributedNotificationCenter.default()
        center.addObserver(wait, selector: #selector(Wait.refused), name: declined, object: nil,
                           suspensionBehavior: .deliverImmediately)
        defer {
            center.removeObserver(wait)
            wait.dismiss()
        }
        let url = FileManager.default.homeDirectoryForCurrentUser
            .appending(path: "Library/Application Support/\(identifier).instance.lock")
        var lock: InstanceLock?
        var coordinator: InstanceLock?
        defer { withExtendedLifetime(coordinator) {} }
        var requested = Set<NSRunningApplication>()
        var deadline = started + .seconds(30)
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
                    diagnostic("Activated existing session")
                    activate(app)
                    return nil
                }
                older.append(app)
            }
            if older.isEmpty, let lock {
                diagnostic("Session acquired after \(started.duration(to: .now).components.seconds) s")
                return lock
            }
            // A refusal can only cancel this attempt while a matching live peer still holds the session.
            if lock == nil, let busy = older.first(where: { wait.refusals.contains(String($0.processIdentifier)) && !$0.isTerminated }) {
                diagnostic("Previous session declined to quit")
                activate(busy)
                return nil
            }
            if !older.isEmpty {
                // Concurrent opens must not send a second quit request during a deferred shutdown.
                if coordinator == nil { coordinator = try InstanceLock(at: url.appendingPathExtension("handoff")) }
                if coordinator != nil {
                    for app in older where requested.insert(app).inserted && isOlder(app) == true {
                        diagnostic(app.terminate() ? "Requested normal quit" : "Quit request unavailable")
                    }
                }
            }
            if ContinuousClock.now >= started + .seconds(1) { wait.show() }
            if ContinuousClock.now >= deadline {
                diagnostic("Still waiting after \(started.duration(to: .now).components.seconds) s")
                // Earlier builds cannot signal refusal. Never force a quit or take a busy lock.
                wait.ask()
                deadline = .now + .seconds(30)
            }
            if wait.cancelled() {
                diagnostic("Launch cancelled while waiting")
                if let busy = older.first(where: { !$0.isTerminated }) { activate(busy) }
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
