import SwiftUI
import CoveCore

@MainActor @Observable
final class Protection {
    private let defaults: UserDefaults
    var history: ProtectionHistory {
        didSet { defaults.set(try? JSONEncoder().encode(history), forKey: "protectionHistory") }
    }
    private(set) var refresh: SignatureRefresh {
        didSet { defaults.set(try? JSONEncoder().encode(refresh), forKey: "signatureRefresh") }
    }
    var automatic: Bool {
        didSet { defaults.set(automatic, forKey: "automaticDefinitions") }
    }
    private(set) var refreshing = false
    private(set) var updateIssue: String?
    var updateFailed: Bool { updateIssue != nil || (automatic && refresh.retryAfter != nil) }
    private(set) var installed = false
    private(set) var ready = false
    private(set) var definitionDate: Date?
    private(set) var canUpdate = false

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        history = defaults.data(forKey: "protectionHistory").flatMap {
            try? JSONDecoder().decode(ProtectionHistory.self, from: $0)
        } ?? ProtectionHistory()
        refresh = defaults.data(forKey: "signatureRefresh").flatMap {
            try? JSONDecoder().decode(SignatureRefresh.self, from: $0)
        } ?? SignatureRefresh()
        automatic = defaults.bool(forKey: "automaticDefinitions")
    }

    func inspect(_ engine: MalwareScanner) {
        guard !refreshing else { return }
        installed = engine.installed
        canUpdate = engine.canUpdate
        definitionDate = engine.definitionDate
        ready = engine.ready
    }

    func updateIfDue(workspace: Workspace, metrics: Metrics) {
        inspect(workspace.malware)
        guard automatic, installed, canUpdate, refresh.next(ready: ready) <= .now else { return }
        update(workspace: workspace, metrics: metrics)
    }

    func update(workspace: Workspace, metrics: Metrics? = nil) {
        guard !refreshing, !workspace.locked, !MalwareScanner.running else { return }
        refreshing = true
        updateIssue = nil
        if metrics == nil { workspace.protectionNotice = nil }
        let job = Task.detached(priority: .utility) { [engine = workspace.malware] in try engine.update() }
        Task {
            let result = await job.result
            refreshing = false
            switch result {
            case .success:
                didRefresh(workspace: workspace, issue: nil)
                if metrics == nil { workspace.protectionNotice = "Signature update completed." }
            case .failure(let error):
                didRefresh(workspace: workspace, issue: error.localizedDescription)
                metrics?.health.notify("signatures", title: "ClamAV update failed",
                    body: "Open Malware Scan to check your definitions.", since: .now)
            }
        }
    }

    func didRefresh(workspace: Workspace, issue: String?) {
        workspace.protectionNotice = nil
        inspect(workspace.malware)
        updateIssue = issue
        refresh.finished(success: issue == nil)
        history.record(.refresh, failed: issue != nil)
        if issue == nil { workspace.maintenance.resetMalwareCheck() }
    }
}

extension Workspace {
    var protectionWarning: Bool {
        let status = maintenance.protection
        let monitoring = maintenance.watchApps || maintenance.watchDownloads || !maintenance.watchedFolders.isEmpty || maintenance.malwareSchedule != .off
        return !detections.isEmpty || status.updateFailed || maintenance.malwareProblem != nil || maintenance.watchWarning != nil ||
            (status.automatic && !status.canUpdate) ||
            ((monitoring || status.automatic) && !status.ready && !status.refreshing)
    }

    var protectionStatus: String {
        let status = maintenance.protection
        if !detections.isEmpty { return "\(detections.count) flagged by ClamAV" }
        if status.refreshing { return "Updating signatures…" }
        if !status.installed { return "ClamAV not detected" }
        if !status.ready { return status.definitionDate == nil ? "Signatures required" : "Signatures out of date" }
        if status.automatic && !status.canUpdate { return "Signature updater unavailable" }
        if status.updateFailed { return "Signature update failed" }
        if maintenance.checkingMalware { return "Checking for malware…" }
        if maintenance.malwareProblem != nil { return "Background scan needs attention" }
        if maintenance.watchWarning != nil { return "Limited event coverage" }
        if maintenance.watchQueued { return "Changes queued for scan" }
        if !maintenance.watchedFolders.isEmpty {
            let count = maintenance.watchedFolders.count + (maintenance.watchDownloads ? 1 : 0)
            return "Watching \(count) \(count == 1 ? "folder" : "folders")" + (maintenance.watchApps ? " and apps" : "")
        }
        if maintenance.watchApps && maintenance.watchDownloads { return "Watching apps and downloads" }
        if maintenance.watchApps { return "Watching apps" }
        if maintenance.watchDownloads { return "Watching downloads" }
        return maintenance.malwareSchedule == .off ? "On-demand scans only" : "Quick Scans scheduled"
    }

    func detectEngine() {
        guard !locked, !maintenance.protection.refreshing else { return }
        maintenance.resetMalwareCheck()
        malware = MalwareScanner()
        maintenance.reconnectWatches(workspace: self)
        maintenance.protection.inspect(malware)
        protectionNotice = malware.installed ? "ClamAV detected." : nil
        if !malware.installed { error = "Couldn’t find ClamAV in the standard locations." }
    }
}
