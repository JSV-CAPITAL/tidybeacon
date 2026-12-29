import SwiftUI
import CoveCore

extension Workspace {
    func saveSources(resetReport: Bool = true) {
        var sources = [String]()
        if includeStore { sources.append("store") }
        if includePublishers { sources.append(AppRelease.publisherScope) }
        else if publisherApprovalPending { sources.append("publisher.review") }
        if includeBrew { sources.append("brew") }
        UserDefaults.standard.set(rememberSources ? sources : nil, forKey: "manualUpdateSources")
        if resetReport { updates = nil }
    }

    func displayedVersions(_ report: UpdateCheck) -> UpdateCheck {
        if let updates, updates.date == report.date { return maintenance.visible(updates) }
        return maintenance.visible(report)
    }

    func continueStoreChecks(retry: Bool) {
        guard !locked, includeStore, rulesAreCurrent(), let report = updates,
              maintenance.visible(report).manualStoreCount(retry ? .failed : .waiting) > 0 else { return }
        let excluded = maintenance.ignoredUpdates
        runScan(.updates) { [applications, catalog, includeStore] scanner, progress in
            try await report.continueStore(apps: applications, catalog: catalog, enabled: includeStore,
                                           retry: retry, excluding: excluded, ignoring: scanner.ignored,
                                           progress: progress)
        } receive: { updated in
            guard self.includeStore, self.rulesAreCurrent(), self.updates?.date == report.date,
                  self.maintenance.ignoredUpdates == excluded else { return }
            let watched = self.verifyingUpdates
            self.updates = updated
            let rows = self.maintenance.visible(updated).rows
            if self.pendingUpdates.manualCount > 0 { self.pendingUpdates.confirmManual(rows) }
            let active = rows.map(\.id).filter(watched.contains)
            if !active.isEmpty { self.watchVersions(active) }
        }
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

    func resumeTracking(_ rows: [UpdateRow]) {
        let paths = rows.filter { $0.manualChannel != nil && pendingUpdates.tracking($0) }.map(\.id)
        if !paths.isEmpty { watchVersions(paths) }
    }

    func trackManual(_ row: UpdateRow) {
        guard !locked, let current = visibleUpdates?.rows.first(where: { $0.id == row.id }),
              current.manualChannel != nil, current.app.version == row.app.version,
              current.offeredVersion == row.offeredVersion else { return }
        pendingUpdates.track(current)
        if pendingUpdates.tracking(current) { watchVersions([row.id]) }
    }

    func openUpdate(_ url: URL, for row: UpdateRow? = nil) {
        guard NSWorkspace.shared.open(url) else {
            error = "Couldn’t open the update source. Check the app’s own update menu."
            return
        }
        guard let updates else { return }
        if let row { watchVersions([row.id]) }
        else { watchVersions(updates.rows.filter { $0.catalog?.status == .appStore }.map(\.id)) }
    }

    private func watchVersions(_ paths: [URL]) {
        verifyingUpdates.formUnion(paths)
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
        guard !result.changed.isEmpty || !result.invalidated.isEmpty else { return version }
        updates = result.report
        verifyingUpdates.subtract(result.invalidated)
        integrityReport = nil
        selectedUpgrades.formIntersection(eligibleUpgrades.map(\.id))
        if pendingUpdates.manualCount > 0 { pendingUpdates.confirmManual(result.changed) }
        for row in result.changed {
            if !pendingUpdates.tracking(row) { verifyingUpdates.remove(row.id) }
            if row.checked && !row.available { maintenance.deferredUpdates.removeValue(forKey: row.app.bundleID.lowercased()) }
        }
        let versions = result.changed.prefix(3).map { "\($0.app.name) \($0.app.version)" }.joined(separator: ", ")
        verificationNote = "Installed version changed · \(versions)" + (result.changed.count > 3 ? " and \(result.changed.count - 3) more" : "")
        if !result.invalidated.isEmpty {
            verificationNote = "An installation changed or disappeared. Check again after updates finish."
        }
        if verifyingUpdates.isEmpty { endVerification() }
        return version
    }
}
