import AppKit
import CoveCore
import Observation

@MainActor @Observable
final class BeaconUpdates {
    var showing = false
    private(set) var checking = false
    private(set) var installing = false
    private(set) var offer: BeaconUpdate.Offer?
    private(set) var previous: String?
    private(set) var events: [BeaconUpdate.Event] = []
    private var didOpen = false

    // Only the first dashboard can confirm the launch, after this process owns the session.
    func dashboardReady() {
        guard !didOpen, !localBuild else { return }
        didOpen = true
        Task {
            do {
                let engine = try await Task.detached(priority: .utility) {
                    try BeaconUpdate.installed()
                }.value
                guard let engine else { return }
                let deadline = ContinuousClock.now + .seconds(30)
                while !NSRunningApplication.current.isFinishedLaunching {
                    guard ContinuousClock.now < deadline else { return }
                    try await Task.sleep(for: .milliseconds(100))
                }
                if let token = ProcessInfo.processInfo.environment["TIDYBEACON_LAUNCH"],
                   UUID(uuidString: token) != nil,
                   let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String {
                    let line = "READY \(token) \(build)\n"
                    // A slow launch may outlive the one-shot supervisor.
                    _ = fcntl(STDOUT_FILENO, F_SETNOSIGPIPE, 1)
                    try? FileHandle.standardOutput.write(contentsOf: Data(line.utf8))
                } else {
                    try await Task.detached(priority: .utility) { try engine.acknowledgeLaunch() }.value
                }
                events = engine.history
            } catch { self.recoveryIssue = error.localizedDescription }
        }
    }

    private(set) var error: String?
    private(set) var recoveryIssue: String?
    private(set) var source: BeaconUpdate?
    var automatic = UserDefaults.standard.bool(forKey: "checkBeaconUpdates") {
        didSet { UserDefaults.standard.set(automatic, forKey: "checkBeaconUpdates") }
    }
    private var nextCheck = UserDefaults.standard.object(forKey: "nextBeaconCheck") as? Date ?? .distantPast
    var localBuild: Bool { Bundle.main.object(forInfoDictionaryKey: "TBUpdateFeed") == nil }
    var version: String {
        let info = Bundle.main.infoDictionary
        return "\(info?["CFBundleShortVersionString"] as? String ?? "—") (\(info?["CFBundleVersion"] as? String ?? "—"))"
    }

    func checkIfDue() {
        if automatic && !localBuild && nextCheck <= .now { check() }
    }

    func open() {
        showing = true
        if let source { events = source.history }
        if offer == nil { check() }
    }

    func check() {
        guard !localBuild, !checking, !installing else { return }
        checking = true
        error = nil
        offer = nil
        source = nil
        previous = nil
        recoveryIssue = nil
        Task {
            defer {
                checking = false
                nextCheck = Date.now + (error == nil ? 86_400 : 3_600)
                UserDefaults.standard.set(nextCheck, forKey: "nextBeaconCheck")
            }
            do {
                guard let engine = try await Task.detached(priority: .utility, operation: {
                    try BeaconUpdate.installed()
                }).value else { throw BeaconRelease.Failure.configuration }
                source = engine
                events = engine.history
                do {
                    previous = try await Task.detached(priority: .utility) { try engine.rollbackVersion() }.value
                } catch { recoveryIssue = error.localizedDescription }
                offer = try await engine.check()
            } catch { self.error = error.localizedDescription }
        }
    }

    func apply(rollback: Bool, workspace: Workspace) {
        guard !installing, !checking, let engine = source, showing,
              !workspace.moving, !workspace.scanning, !workspace.reviewing,
              !workspace.maintenance.protection.refreshing,
              rollback ? previous != nil : offer != nil else { return }
        installing = true
        workspace.maintenance.interrupt()
        error = nil
        let selected = offer
        Task {
            do {
                let scheduled = try await Task.detached(priority: .userInitiated) {
                    if rollback { try engine.rollback() }
                    else if let selected { try await engine.install(selected) }
                    else { throw BeaconRelease.Failure.configuration }
                    do { try engine.scheduleRelaunch(); return true }
                    catch { return false }
                }.value
                installing = false
                if scheduled {
                    NSApp.terminate(nil)
                } else {
                    offer = nil
                    previous = nil
                    source = nil
                    error = "The app was exchanged, but automatic reopening couldn’t start. Quit and reopen TidyBeacon from Applications. Both copies are preserved."
                }
            } catch {
                installing = false
                self.error = error.localizedDescription
                offer = nil
                previous = nil
            }
        }
    }
}
