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
                try await Task.detached(priority: .userInitiated) {
                    if rollback { try engine.rollback() }
                    else if let selected { try await engine.install(selected) }
                    else { throw BeaconRelease.Failure.configuration }
                }.value
                installing = false
                NSApp.terminate(nil)
            } catch {
                installing = false
                self.error = error.localizedDescription
                offer = nil
                previous = nil
            }
        }
    }
}
