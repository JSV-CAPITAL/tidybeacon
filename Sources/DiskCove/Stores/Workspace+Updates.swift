import SwiftUI
import CoveCore

extension Workspace {
    func saveSources(resetReport: Bool = true) {
        var sources = [String]()
        if includeStore { sources.append("store") }
        if includePublishers { sources.append("publisher") }
        if includeBrew { sources.append("brew") }
        UserDefaults.standard.set(rememberSources ? sources : nil, forKey: "manualUpdateSources")
        if resetReport { updates = nil }
    }

    func displayedVersions(_ report: UpdateCheck) -> UpdateCheck {
        if let updates, updates.date == report.date { return maintenance.visible(updates) }
        return maintenance.visible(report)
    }

    func deferUpdate(_ row: UpdateRow, until date: Date? = nil) {
        let key = row.app.bundleID.lowercased()
        maintenance.deferredUpdates[key] = UpdateDeferral(row: row, remindAt: date)
        verifyingUpdates.remove(row.id)
        selectedUpgrades.formIntersection(eligibleUpgrades.map(\.id))
    }

    func endVerification() {
        verificationTask?.cancel()
        verificationTask = nil
        verifyingUpdates.removeAll()
    }

    func openUpdate(_ url: URL, for row: UpdateRow? = nil) {
        guard NSWorkspace.shared.open(url) else {
            error = "Couldn’t open the update source. Check the app’s own update menu."
            return
        }
        guard let updates else { return }
        if let row { verifyingUpdates.insert(row.id) }
        else { verifyingUpdates.formUnion(updates.rows.filter { $0.catalog?.status == .appStore }.map(\.id)) }
        guard !verifyingUpdates.isEmpty else { return }
        verificationTask?.cancel()
        verificationNote = nil
        verificationTask = Task { [weak self] in
            for _ in 0..<40 {
                do { try await Task.sleep(for: .seconds(15)) } catch { return }
                guard let self, !self.verifyingUpdates.isEmpty else { return }
                await self.verifyHandoffs()
            }
            guard !Task.isCancelled, let self, !self.verifyingUpdates.isEmpty else { return }
            self.endVerification()
            self.verificationNote = "No further version changes confirmed. Use Check Again after installation."
        }
    }

    @discardableResult
    func verifyHandoffs(including path: URL? = nil) async -> String? {
        guard !locked, let report = updates, path != nil || !verifyingUpdates.isEmpty else { return nil }
        let watched = verifyingUpdates
        var paths = watched
        if let path { paths.insert(path) }
        let result = await report.rechecking(paths, using: applications)
        guard !Task.isCancelled, !locked, updates?.date == report.date,
              watched == verifyingUpdates else { return nil }
        let version = path.flatMap { result.verified[$0] }
        guard !result.changed.isEmpty else { return version }
        updates = result.report
        selectedUpgrades.formIntersection(eligibleUpgrades.map(\.id))
        for row in result.changed {
            verifyingUpdates.remove(row.id)
            if row.checked && !row.available { maintenance.deferredUpdates.removeValue(forKey: row.app.bundleID.lowercased()) }
        }
        let versions = result.changed.prefix(3).map { "\($0.app.name) \($0.app.version)" }.joined(separator: ", ")
        verificationNote = "Installed version changed · \(versions)" + (result.changed.count > 3 ? " and \(result.changed.count - 3) more" : "")
        if verifyingUpdates.isEmpty { endVerification() }
        return version
    }
}
