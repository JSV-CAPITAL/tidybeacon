import CoveCore
import Foundation

// Compose existing local observations only. Opening the summary never starts a scan or a lookup.
extension Metrics {
    func assessment(for workspace: Workspace, at now: Date = .now) -> MacHealth {
        let settings = workspace.maintenance
        var readings = health.liveReadings
        let processes = health.processes
        let issue = health.processAdvice
        let incomplete = processes?.incomplete == true || processes?.workersIncomplete == true
        let activity = processes == nil ? "Waiting for process samples." :
            incomplete ? "Some activity couldn’t be measured." : "No active app alerts."
        readings.append(.init(.processes, issue != nil ? .review : processes == nil ? .unknown : incomplete ? .partial : .measured,
                              at: processes?.date, evidence: issue ?? activity,
                              guidance: "Review sustained activity and confirm any quit request yourself.", action: "Running Apps"))
        if let rapid = trends.rapid {
            readings.append(.init(.growth, rapid.secondsToReserve <= 900 ? .urgent : .review,
                                  at: rapid.date, evidence: rapid.estimate,
                                  guidance: "Review recent disk activity and check your free-space reserve.",
                                  action: "Investigate storage"))
        } else if let growth = trends.alert {
            readings.append(.init(.growth, .review, at: trends.current?.date, evidence: growth,
                                  guidance: "Compare folders and time periods before deciding what to keep.", action: "Storage history"))
        }
        readings.append(health.driveReading ?? .init(.drive, .optional, at: nil, evidence: "No drive self-report this session.",
                                                    guidance: "Disk Health can request a read-only SMART check.", action: "Disk Health"))
        if latest?.battery != nil || health.batteryReading != nil {
            readings.append(health.batteryReading ?? .init(.battery, .optional, at: nil, evidence: "No battery condition reading.",
                                                          guidance: "See the system report for battery condition.", action: "Battery details"))
        }
        let watching = settings.watchApps || settings.watchDownloads || !settings.watchedFolders.isEmpty ||
            settings.malwareSchedule != .off || settings.protection.automatic
        if let helper = settings.helperStatus, helper.incomplete, !watching {
            readings.append(.init(.protection, .partial, at: helper.date, evidence: "The last background helper check was incomplete.",
                                  guidance: "Review the helper’s coverage and limitations.", action: "Protection settings"))
        } else if watching {
            let limited = settings.protection.refreshing || settings.watchQueued
            readings.append(.init(.protection, workspace.configurationWarning ? .review : limited ? .partial : .measured,
                                  at: now, evidence: workspace.configurationStatus,
                                  guidance: "Monitoring status describes the configured checks. Review their coverage separately.",
                                  action: "Protection settings"))
        } else {
            readings.append(.init(.protection, .off, at: nil, evidence: "Optional ClamAV monitoring is off.",
                                  guidance: "You can use manual checks independently.", action: "Protection settings"))
        }
        readings.append(workspace.malwareEvidence(at: now))
        readings.append(workspace.signatureEvidence(at: now))
        readings.append(workspace.versionEvidence(at: now))
        return MacHealth(readings, at: now, changes: health.observedChanges)
    }
}

extension Workspace {
    fileprivate func malwareEvidence(at now: Date) -> MacHealth.Item {
        let action = "Malware Scan"
        if let pending = MacHealth.pendingMalware(detections.map(\.observed),
                                                  helperCount: maintenance.helperStatus?.flagged ?? 0,
                                                  lastFlaggedAt: maintenance.helperStatus?.lastFlaggedAt, at: now) {
            return pending
        }
        guard let report = malwareReport else {
            return .init(.malware, .optional, at: nil, evidence: "No scan result available.",
                         guidance: "Manual malware scanning requires a configured engine.", action: action)
        }
        if report.priorAlerts > 0 {
            return .init(.malware, .review, at: report.date, evidence: "\(report.scope.title) · \(report.summary)",
                         guidance: "Earlier batches had findings. Rescan this location to locate flagged items.", action: action)
        }
        return .init(.malware, report.partial || report.priorChecked + report.checked == 0 ? .partial : .measured, at: report.date,
                     evidence: "\(report.scope.title) · \(report.summary)", guidance: "Results apply only to files checked in that scan.",
                     action: action)
    }

    fileprivate func signatureEvidence(at now: Date) -> MacHealth.Item {
        MacHealth.signatures(report: integrityReport, monitoring: maintenance.monitorIntegrity,
                             history: maintenance.integrityHistory, manualEnabled: maintenance.signatures,
                             problem: maintenance.integrityProblem, helper: maintenance.helperStatus, at: now)
    }

    fileprivate func versionEvidence(at now: Date) -> MacHealth.Item {
        let action = "App Updates"
        let guidance = "Compare versions again before installing. Hidden and deferred offers are excluded."
        if maintenance.updateSchedule != .off, let problem = maintenance.versionProblem {
            return .init(.updates, .review, at: now, evidence: problem, guidance: guidance, action: action)
        }
        guard let check = [updates, maintenance.pendingVersions].compactMap({ $0 }).max(by: { $0.date < $1.date }) else {
            return .init(.updates, maintenance.updates || maintenance.updateSchedule != .off ? .optional : .off, at: nil,
                         evidence: "No version comparison available.", guidance: guidance, action: action)
        }
        let rows = maintenance.visible(check).rows
        let available = rows.filter(\.available).count
        let compared = rows.filter(\.checked).count
        let limited = compared == 0 || compared < rows.count || check.catalogFailed || !check.warnings.isEmpty
        return .init(.updates, available > 0 ? .review : limited ? .partial : .measured, at: check.date,
                     evidence: "\(compared) of \(rows.count) versions compared · \(available) possible updates" + (limited ? " · Partial" : ""),
                     guidance: guidance, action: action)
    }
}
