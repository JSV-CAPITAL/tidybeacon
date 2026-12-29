import SwiftUI
import CoveCore

@MainActor @Observable
final class Protection {
    private let defaults: UserDefaults
    var coverage: ProtectionCoverage {
        didSet { defaults.set(try? JSONEncoder().encode(coverage), forKey: "protectionCoverage") }
    }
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
    var updateFailed: Bool { updateIssue != nil || refresh.retryAfter != nil }
    private(set) var installed = false
    private(set) var signatures = MalwareScanner.Signatures.missing
    var ready: Bool { installed && signatures.ready }
    private(set) var canUpdate = false
    private(set) var testedAt: Date?
    private(set) var testFailed = false
    var unfinished: ProtectionHistory.Action? {
        didSet { defaults.set(unfinished?.rawValue, forKey: "unfinishedMalwareScan") }
    }
    var checkpoint: ManualScanCheckpoint? {
        didSet { defaults.set(checkpoint?.saved, forKey: "manualMalwareCheckpoint") }
    }

    func forgetScan() {
        checkpoint = nil
        unfinished = nil
    }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        coverage = defaults.data(forKey: "protectionCoverage").flatMap {
            $0.count <= 4096 ? try? JSONDecoder().decode(ProtectionCoverage.self, from: $0) : nil
        } ?? ProtectionCoverage()
        history = defaults.data(forKey: "protectionHistory").flatMap {
            try? JSONDecoder().decode(ProtectionHistory.self, from: $0)
        } ?? ProtectionHistory()
        refresh = defaults.data(forKey: "signatureRefresh").flatMap {
            try? JSONDecoder().decode(SignatureRefresh.self, from: $0)
        } ?? SignatureRefresh()
        automatic = defaults.bool(forKey: "automaticDefinitions")
        if let saved = defaults.string(forKey: "unfinishedMalwareScan").flatMap(ProtectionHistory.Action.init(rawValue:)),
           [.quick, .full, .custom, .selfTest].contains(saved) { unfinished = saved }
        if let data = defaults.data(forKey: "manualMalwareCheckpoint") {
            if let saved = ManualScanCheckpoint.restore(data), saved.action == unfinished { checkpoint = saved }
            else { defaults.removeObject(forKey: "manualMalwareCheckpoint") }
        }
    }

    func inspect(_ engine: MalwareScanner, redetected: Bool = false) {
        if let checkpoint, !(0...86_400).contains(Date.now.timeIntervalSince(checkpoint.started)) {
            self.checkpoint = nil
        }
        guard !refreshing else { return }
        let current = engine.signatures
        installed = engine.installed
        if redetected || signatures != current || !installed { testedAt = nil }
        canUpdate = engine.canUpdate
        signatures = current
    }

    func test(workspace: Workspace) {
        guard !workspace.locked, ready, !refreshing, !MalwareScanner.running else { return }
        workspace.protectionNotice = nil
        testedAt = nil
        testFailed = false
        if unfinished == nil { unfinished = .selfTest }
        workspace.runScan(.malware, failed: {
            self.testFailed = true
            self.history.record(.selfTest, failed: true)
            self.inspect(workspace.malware)
        }) { [engine = workspace.malware] _, progress in
            progress("Testing ClamAV with a temporary text file", 0)
            try engine.selfTest()
        } receive: { _ in
            self.inspect(workspace.malware)
            if self.unfinished == .selfTest { self.unfinished = nil }
            self.testedAt = .now
            self.history.record(.selfTest)
        }
    }

    func mergeRefresh(_ schedule: SignatureRefresh?) {
        guard let schedule, let attempt = schedule.lastAttempt, attempt > (refresh.lastAttempt ?? .distantPast) else { return }
        refresh.merge(schedule)
    }

    func updateIfDue(workspace: Workspace, metrics: Metrics) {
        inspect(workspace.malware)
        guard automatic, installed, canUpdate, refresh.next(ready: ready) <= .now else { return }
        update(workspace: workspace, metrics: metrics)
    }

    func update(workspace: Workspace, metrics: Metrics? = nil) {
        guard !refreshing, !workspace.locked, !MalwareScanner.running, !workspace.maintenance.helper.isChecking else { return }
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
        if issue == nil { workspace.maintenance.retryProtection(workspace: workspace) }
    }
}

extension Workspace {
    var protectionWarning: Bool {
        !detections.isEmpty || maintenance.helperWarning != nil || configurationWarning
    }

    // Mac Health shows retained findings and helper notices separately from engine readiness.
    var configurationWarning: Bool {
        let status = maintenance.protection
        let monitoring = maintenance.watchApps || maintenance.watchDownloads || !maintenance.watchedFolders.isEmpty || maintenance.malwareSchedule != .off
        return status.updateFailed || status.testFailed || maintenance.malwareProblem != nil || maintenance.watchWarning != nil ||
            (status.automatic && !status.canUpdate) ||
            ((monitoring || status.automatic) && !status.ready && !status.refreshing)
    }

    var protectionStatus: String {
        if !detections.isEmpty { return "\(detections.count) flagged by ClamAV" }
        if let warning = maintenance.helperWarning { return warning }
        return configurationStatus
    }

    var configurationStatus: String {
        let status = maintenance.protection
        if status.refreshing { return "Updating signatures…" }
        if !status.installed { return "ClamAV not detected" }
        switch status.signatures {
        case .missing: return "Signatures required"
        case .invalid: return "Signatures damaged or invalid"
        case .inaccessible: return "Check signature folder access"
        case .stale: return "Signatures out of date"
        case .current: break
        }
        if status.automatic && !status.canUpdate { return "Signature updater unavailable" }
        if status.updateFailed { return "Signature update failed" }
        if status.testFailed { return "Scanner self-test failed" }
        if busy == .malware { return status.unfinished == .selfTest ? "Testing ClamAV…" : "Scanning for malware…" }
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
        maintenance.protection.inspect(malware, redetected: true)
        protectionNotice = malware.installed ? "ClamAV detected." : nil
        if !malware.installed { error = "Couldn’t find ClamAV in the standard locations." }
    }
}
