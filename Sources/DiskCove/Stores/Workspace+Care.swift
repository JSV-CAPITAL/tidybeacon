import Foundation
import CoveCore

extension Workspace {
    var selectedTaskCount: Int {
        (picks[.overview]?.count ?? 0) + selectedHelpers.count + selectedUpgrades.count + (refreshDefinitions ? 1 : 0)
    }

    var eligibleUpgrades: [AppUpgrade] {
        guard let versions = care?.updates, versions.date == updates?.date else { return [] }
        return displayedVersions(versions).rows.compactMap(\.installable).filter { $0.enabled(brew: includeBrew, publishers: includePublishers) }
    }

    var eligibleHelpers: [StartupItem] {
        guard care?.options.enabledChecks.contains(.agents) == true else { return [] }
        return care?.startup?.items.filter {
            $0.enabled == true && $0.source == .userAgent && !$0.needsReview &&
                $0.blocked == nil && $0.program != nil && !ignored.overlaps($0.url)
        } ?? []
    }

    var canRefreshSignatures: Bool {
        let status = maintenance.protection
        return status.installed && status.canUpdate && !status.refreshing && !MalwareScanner.running
    }

    func clearTaskSelection() {
        previewNotice = nil
        picks[.overview] = nil
        selectedUpgrades.removeAll()
        selectedHelpers.removeAll()
        refreshDefinitions = false
    }

    func reviewTasks() {
        guard !locked, let care else { return }
        maintenance.refreshGoal()
        let files = Set((picks[.overview] ?? [:]).keys)
        let cleanup = care.cleanup.plan(selecting: files)
        let helpers = eligibleHelpers.filter { selectedHelpers.contains($0.id) }
        let upgrades = eligibleUpgrades.filter { selectedUpgrades.contains($0.id) }
        guard !refreshDefinitions || canRefreshSignatures,
              let plan = CarePlan(cleanup: cleanup, helpers: helpers, refresh: refreshDefinitions, upgrades: upgrades,
                                  goal: maintenance.remainingGoal),
              plan.count == selectedTaskCount else {
            error = "Some selected tasks are no longer available. Clear the selection and scan again."
            return
        }
        toolRequest = ToolRequest(action: .smart(plan))
    }

    func followUp(for report: CareReport, plan: CarePlan) -> [String] {
        let checks = checks(for: report)
        let partial = checks.filter { $0.status == .partial || $0.status == .unavailable }.map(\.title)
        var notes = [String]()
        if !partial.isEmpty { notes.append("Incomplete checks · " + partial.joined(separator: ", ")) }
        let flagged = checks.filter {
            $0.category == .protection && $0.count > 0
        }.map(\.title)
        if !flagged.isEmpty { notes.append("Review protection findings · " + flagged.joined(separator: ", ")) }
        let remaining = report.cleanup.count - (plan.cleanup?.count ?? 0)
        if remaining > 0 { notes.append("Cleanup items left unselected · \(remaining.formatted())") }
        let other = (checks.first { $0.id == .updates }?.count ?? 0) - (plan.updates?.items.count ?? 0)
        if other > 0 { notes.append("Other possible app updates · \(other.formatted())") }
        return notes
    }
}
