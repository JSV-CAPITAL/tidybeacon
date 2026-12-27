import AppKit
import CoveCore

extension ToolRequest {
    var updateQueue: UpdateQueue? {
        switch action {
        case .upgrade(let queue): queue
        case .smart(let plan): plan.updates
        default: nil
        }
    }
}

/// Consent applies only to the reviewed launch of the reviewed installation.
struct UpdateQuitTarget: Sendable {
    let app: InstalledApp
    let pid: pid_t
    let launched: Date

    @MainActor init?(_ row: UpdateRow) {
        let matches = NSRunningApplication.runningApplications(withBundleIdentifier: row.app.bundleID)
        guard matches.count == 1, let running = matches.first, let date = running.launchDate,
              running.bundleURL?.path == row.app.url.path, running.activationPolicy == .regular,
              running.isFinishedLaunching, !running.isTerminated, running != .current,
              AppUsage.allowsQuit(bundleID: running.bundleIdentifier, location: running.bundleURL) else { return nil }
        app = row.app
        pid = running.processIdentifier
        launched = date
    }

    @MainActor func request(_ item: AppUpgrade, applications: Applications) async {
        guard item.bundleID == app.bundleID, item.appURL == app.url,
              applications.matchesForUpdate(app), !Task.isCancelled,
              let running = NSRunningApplication(processIdentifier: pid), running.launchDate == launched,
              running.bundleIdentifier == app.bundleID, running.bundleURL?.path == app.url.path,
              running.activationPolicy == .regular, !running.isTerminated,
              NSRunningApplication.runningApplications(withBundleIdentifier: app.bundleID).count == 1,
              running.terminate() else { return }
        for _ in 0..<40 {
            if running.isTerminated || Task.isCancelled { return }
            try? await Task.sleep(for: .milliseconds(250))
        }
    }
}

struct UpdateRun {
    let queue: UpdateQueue
    var current: String?
    var results: [String: ActivityRecord] = [:]
}

extension Workspace {
    func noteUpdate(_ item: AppUpgrade, result: ActivityRecord?) {
        updateRun?.current = result == nil ? item.id : nil
        if let result {
            updateRun?.results[item.id] = result
            pendingUpdates.record(result, for: item)
        }
    }

    func reviewRemaining(_ report: UpdateCheck) {
        let visible = maintenance.visible(report)
        let queue = pendingUpdates.recheck(visible)
        if pendingUpdates.manualCount > 0 { resumeTracking(visible.rows) }
        if let queue {
            toolRequest = ToolRequest(action: .upgrade(queue))
        } else if pendingUpdates.manualCount > 0 && pendingUpdates.manualCount == pendingUpdates.count {
            verificationNote = "Manual updates remain. Review Guided updates or enable their source and check again."
        } else if pendingUpdates.count == 0 {
            verificationNote = "The requested versions or newer are already installed."
        } else {
            verificationNote = "No matching updates are ready. Check enabled sources, hidden apps and changed releases. Review any installation errors in Activity."
        }
    }
}
