import SwiftUI
import CoveCore

struct FolderPrivacyButton: View {
    let workspace: Workspace
    var full = false

    var body: some View {
        Button(full ? "Full Disk Access…" : "Files and Folders…") {
            let pane = full ? "Privacy_AllFiles" : "Privacy_FilesAndFolders"
            guard let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?" + pane),
                  NSWorkspace.shared.open(url) else {
                workspace.error = "Open System Settings → Privacy & Security to review access."
                return
            }
        }
    }
}

struct ScanCoverageView: View {
    let workspace: Workspace
    let report: CareReport

    var body: some View {
        let checks = workspace.checks(for: report)
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Button { workspace.showingCoverage = false; workspace.showingSuggestions = false } label: {
                    Label(report.options.isQuick ? "Quick Scan results" : "All five categories", systemImage: "chevron.left")
                }.buttonStyle(.link)
                Spacer()
                Text("\(report.options.isQuick ? "Quick Scan" : "Full scan") · \(report.date.formatted(date: .abbreviated, time: .shortened))")
                    .font(.callout).foregroundStyle(.secondary)
            }
            HStack(spacing: 12) {
                Text("Scan Coverage").font(.title2.bold())
                Spacer()
                count("complete", checks, .complete)
                count("partial", checks, .partial)
                count("unavailable", checks, .unavailable)
                count("off", checks, .off)
            }
            if let notice = workspace.coverageNotice {
                Label(notice, systemImage: "info.circle").foregroundStyle(Color.ocean)
            }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 10) {
                    Text(report.options.isQuick
                         ? "Only local Quick Scan checks are listed. Continue with Deep Scan for personal folders, Xcode, installed apps and enabled extras."
                         : "Retries use the original settings. Review changed files, helpers and app updates again. Use Rescan to apply new options.")
                        .font(.callout).foregroundStyle(.secondary)
                    if !report.options.isQuick { FolderCoverage(report: report.smart) }
                    ForEach([CareStatus.unavailable, .partial, .complete, .off], id: \.self) { status in
                        ForEach(checks.filter { $0.status == status }) { check in
                            CheckRow(workspace: workspace, check: check, coverage: report)
                        }
                    }
                }.padding(1)
            }
        }.tint(.ocean)
    }

    private func count(_ title: String, _ checks: [CareCheck], _ status: CareStatus) -> some View {
        let value = checks.filter { $0.status == status }.count
        return Text("\(value) \(title)").font(.callout.weight(.medium)).monospacedDigit()
            .foregroundStyle(value > 0 && (status == .partial || status == .unavailable) ? Color.orange : .secondary)
    }
}

struct CheckGuidance: View {
    let workspace: Workspace
    let report: CareReport
    let check: CareCheck

    var body: some View {
        if check.status != .off {
            if check.status != .complete { guidance }
            let related = report.checks.filter {
                $0.id != check.id && $0.status != .off && check.id.retryGroup.contains($0.id)
            }
            if !related.isEmpty {
                Text("Also refreshes " + related.map(\.title).joined(separator: ", "))
                    .font(.caption).foregroundStyle(.secondary)
            }
            if let date = report.checks.first(where: { $0.id == check.id })?.checkedAt {
                Text("Retried \(date.formatted(date: .abbreviated, time: .standard))")
                    .font(.caption).foregroundStyle(Color.ocean)
            }
        }
    }

    @ViewBuilder private var guidance: some View {
        switch check.id {
        case .files, .duplicates, .similar:
            if check.id == .duplicates, let coverage = report.smart.duplicates?.duplicateCoverage {
                DuplicateIssues(coverage: coverage)
            }
            if report.smart.coverage.contains(where: { $0.accessDenied > 0 }) {
                Text("macOS denied access. Review the affected folders above, then retry.")
                FolderPrivacyButton(workspace: workspace)
            }
            if report.smart.coverage.contains(where: { $0.status == "Ignored" }) {
                Text("Ignored folders stay protected on retry.")
                Button("Review Ignore List") { workspace.page = .ignored }
            }
            if report.smart.coverage.contains(where: { $0.accessDenied == 0 && ($0.status == "Unavailable" || $0.status == "Partial") }) {
                Text("Check that these folders still exist locally. Packages, repositories and online-only items stay excluded.")
            } else if check.id != .duplicates, report.smart.coverage.allSatisfy({ $0.skipped == 0 }) {
                Text("Some comparisons failed. Wait for files to finish changing, then retry.")
            }
        case .cleanup:
            if report.smart.cleanup.accessDenied > 0 {
                Text("macOS denied access. Check folder permissions before retrying.")
                FolderPrivacyButton(workspace: workspace)
            }
            if let issue = report.smart.cleanup.issues.first { Text(issue).textSelection(.enabled) }
        case .mail where report.mail?.running == true: EmptyView()
        case .mail, .trash:
            Text("Check that the location is available. Protected data may require optional Full Disk Access.")
            FolderPrivacyButton(workspace: workspace, full: true)
        case .malware: malware
        case .browser:
            if report.browsers?.running.isEmpty != false { Text("Close any active browser profiles and retry.") }
        case .running: Text("Leave TidyBeacon open for a minute, then retry while the app is running. Only the same app instance keeps its history.")
        case .updates: Text("Check your connection. Retrying contacts your enabled update sources.")
        case .startup, .agents: Text("Review unknown helpers in Login Items & Extensions before changing them.")
        case .developer, .advanced: Text("Finish builds and close apps using these folders before retrying.")
        case .integrity, .unused, .leftovers: Text("Finish app installations or updates, then retry.")
        }
    }

    @ViewBuilder private var malware: some View {
        let status = workspace.maintenance.protection
        if status.refreshing {
            ProgressView("Updating signatures…").controlSize(.small)
        } else if !status.installed {
            Text("Open Malware Scan for ClamAV setup, then check again.")
            Button("Detect ClamAV") { workspace.detectEngine() }
        } else if !status.ready && status.canUpdate {
            Button("Update Signatures Online") { status.update(workspace: workspace) }
                .disabled(!workspace.canRefreshSignatures)
        } else {
            Text(status.ready ? "Retry Quick Scan or open Malware Scan for details." : "Open Malware Scan to set up signature updates.")
        }
        if let issue = status.updateIssue { Text(issue).foregroundStyle(.orange) }
    }
}
