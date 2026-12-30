import CoveCore
import SwiftUI

struct ProtectionCoverageView: View {
    let workspace: Workspace
    private var maintenance: Maintenance { workspace.maintenance }
    @State private var confirming = false

    var body: some View {
        TimelineView(.periodic(from: .now, by: 60)) { context in
            let now = max(context.date, Date.now)
            let local = maintenance.protection.coverage.entries(at: now)
            let helper = maintenance.helperStatus?.coverage?.entries(at: now) ?? []
            VStack(alignment: .leading, spacing: 8) {
                Label("Monitoring coverage", systemImage: "list.bullet.clipboard").font(.headline)
                if maintenance.coverageTargets.isEmpty {
                    Text("No scans scheduled. Choose App Integrity or enable background checks below.")
                        .foregroundStyle(.secondary)
                } else {
                    Text("App Integrity checks signatures and helpers only. ClamAV checks eligible files for malware. A completed check can still have findings.")
                        .foregroundStyle(.secondary)
                    ForEach(maintenance.coverageTargets, id: \.self) { target in
                        Divider()
                        row(target, local: local.first { $0.target == target },
                            helper: helper.first { $0.target == target }, now: now)
                    }
                    Text("Scheduled checks resume in batches while idle. App and helper track progress separately. Rescan includes older eligible files. Choose Continue for each further manual batch in this session. Ignore rules and scan limits still apply.")
                        .foregroundStyle(.secondary)
                }
                if !local.isEmpty || !helper.isEmpty {
                    Divider()
                    DisclosureGroup("Recent checks on this Mac") {
                        VStack(alignment: .leading, spacing: 7) {
                            Text("Up to 12 results each from the app and helper over 31 days. No filenames, paths or threat names are saved in these diagnostics.")
                                .foregroundStyle(.secondary)
                            history("TidyBeacon", entries: local)
                            history("Helper", entries: helper)
                            Button("Clear Diagnostics…") { confirming = true }
                                .disabled(maintenance.coverageBusy)
                        }.frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            }
            .font(.callout).fixedSize(horizontal: false, vertical: true)
            .padding(14).panel()
        }
        .alert("Clear monitoring diagnostics?", isPresented: $confirming) {
            Button("Cancel", role: .cancel) {}
            Button("Clear Diagnostics", role: .destructive) {
                do { try maintenance.clearCoverage() }
                catch { workspace.error = "Couldn’t clear diagnostics. Check folder access and wait for any checks to finish." }
            }
        } message: {
            Text("Clear the app and helper check summaries. Batch progress, schedules, alerts, app comparisons, Protection History and quarantine will stay in place.")
        }
    }

    private func row(_ target: ProtectionCoverage.Target, local: ProtectionCoverage.Entry?,
                     helper: ProtectionCoverage.Entry?, now: Date) -> some View {
        let timing = maintenance.coverageTiming(target, at: now)
        let pending = maintenance.manualBatches[target] != nil
        let last = [local?.lastSuccess, helper?.lastSuccess].compactMap { $0 }
            .filter { now.timeIntervalSince($0) <= 31 * 86_400 }.max()
        let title = maintenance.coverageTitle(target)
        let canCheck = target == .integrity ? maintenance.canRefreshIntegrity : maintenance.protection.ready
        return HStack {
            VStack(alignment: .leading, spacing: 4) {
                Text(verbatim: title).font(.headline).lineLimit(1).truncationMode(.middle).help(title)
                Text("Last complete · \(last?.formatted() ?? "None recorded")   Next · \(timing.next)")
                    .foregroundStyle(.secondary)
                if let issue = timing.issue {
                    Label(issue, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                }
                if let note = maintenance.handoffNotes[target] {
                    Text(note).foregroundStyle(.secondary)
                }
                if timing.active {
                    Label("Checking…", systemImage: "clock")
                } else if let local {
                    Text("App · \(detail(local))")
                        .foregroundStyle(local.outcome.isComplete && local.alerts == 0 ? Color.secondary : Color.orange)
                }
                if let helper {
                    Text("Helper · \(detail(helper))")
                        .foregroundStyle(helper.outcome.isComplete && helper.alerts == 0 ? Color.secondary : Color.orange)
                }
            }
            Spacer()
            Button(pending ? "Continue" : target == .integrity ? "Recheck" : "Rescan") {
                maintenance.rescan(target, workspace: workspace)
            }.disabled(maintenance.coverageBusy || !canCheck)
                .accessibilityLabel(pending ? "Continue manual scan of \(title)" : "Check \(title) again")
        }
    }

    @ViewBuilder
    private func history(_ source: String, entries: [ProtectionCoverage.Entry]) -> some View {
        if !entries.isEmpty {
            Text(source).font(.headline)
            ForEach(entries.indices, id: \.self) { index in
                let entry = entries[index]
                if source == "TidyBeacon", entry.outcome == .interrupted, index == 0,
                   maintenance.coverageTiming(entry.target, at: .now).active {
                    Text("\(maintenance.coverageTitle(entry.target)) · Checking…")
                } else {
                    Text("\(entry.date.formatted()) · \(maintenance.coverageTitle(entry.target)) · \(detail(entry))")
                }
            }
        }
    }

    private func detail(_ entry: ProtectionCoverage.Entry) -> String {
        guard let checked = entry.checked else { return entry.outcome.message }
        let alerts = entry.target == .integrity ? "\(entry.alerts) changes" : "\(entry.alerts) flagged"
        let skipped = (entry.skipped ?? 0) > 0 ? " · \(entry.skipped ?? 0) skipped" : ""
        return "\(entry.outcome.message) · \(checked) checked\(skipped) · \(alerts)"
    }
}
