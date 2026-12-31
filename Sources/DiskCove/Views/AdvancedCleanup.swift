import SwiftUI
import CoveCore

struct AdvancedCleanup: View {
    let workspace: Workspace
    @State private var revision = 0

    var body: some View {
        if revision == 0 {
            VStack(spacing: 18) {
                ScanEmblem(symbol: "shippingbox")
                Text("Review app, developer and device storage").font(.title.bold())
                Text("Review old app caches, package downloads, build caches and diagnostic reports. Possible broken or obsolete settings appear under Protected.")
                    .font(.system(size: 14)).foregroundStyle(.secondary)
                Text("This local scan checks older app preferences, may ask for access to Downloads or backups, and queries Xcode for simulators and runtimes.")
                    .foregroundStyle(.secondary)
                RuleGuide()
                Button("Scan Advanced Storage") { revision += 1 }
                    .buttonStyle(BeaconButton()).controlSize(.large).disabled(workspace.locked)
            }
            .lineSpacing(3).multilineTextAlignment(.center).frame(maxWidth: 460)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            Inspection(title: "Checking package caches, device data and installers…",
                       load: { [advanced = workspace.advanced, ignored = workspace.ignored] in
                try advanced.scan(ignoring: ignored, isRunning: appIsRunning)
            }) { report in
                AdvancedReview(workspace: workspace, report: report) { revision += 1 }
            }.id(revision)
        }
    }
}

private struct RuleGuide: View {
    @State private var showing = false

    var body: some View {
        Button("Cleanup Rules") { showing = true }.tint(.ocean)
            .popover(isPresented: $showing) {
                VStack(alignment: .leading, spacing: 12) {
                    Text("Cleanup rules · v\(CleanupRules.revision)").font(.title2.bold())
                    Text("High confidence means a known cache layout or a specific package naming pattern. Moderate matches include unfinished downloads. Limited matches need investigation and stay protected.")
                    Text("Desktop app folders").font(.headline)
                    Text(CleanupRules.desktopFolders.joined(separator: ", ")).foregroundStyle(.secondary)
                    Text("Signal, Element, Zulip and Insomnia also require a signed installation and recoverable Trash destination. Only their generated caches are checked.")
                    Text("Generated caches require a matching index, a closed app and 30 days of inactivity. Older preference files are checked locally for format errors and missing app registrations. No preference values are saved.")
                    Text("Confidence describes the rule match. Review the consequences with the lightbulb beside an item.")
                        .font(.callout).foregroundStyle(.secondary)
                }.multilineTextAlignment(.leading).frame(width: 350, alignment: .leading).fixedSize(horizontal: false, vertical: true).padding(18)
            }
    }
}

private struct AdvancedReview: View {
    let workspace: Workspace
    let report: AdvancedStorage.Report
    let rescan: () -> Void
    @State private var managed = false
    @State private var selection = Set<URL>()

    var body: some View {
        let items = report.entries.compactMap(\.selection)
        let protectedCount = report.entries.count - items.count
        let selected = items.filter { selection.contains($0.url) }
        let groups = Dictionary(grouping: report.entries.filter { ($0.selection == nil) == managed }, by: \.kind)
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Picker("Storage review", selection: $managed) {
                    Text("Cleanup (\(items.count))").tag(false)
                    Text("Protected (\(protectedCount))").tag(true)
                }.labelsHidden().pickerStyle(.segmented).frame(width: 310)
                Spacer()
                RuleGuide()
                Button(action: rescan) { Label("Rescan", systemImage: "arrow.clockwise") }
                    .disabled(workspace.locked)
            }
            Label(managed ? "Manage these items in their original apps. TidyBeacon won’t move them."
                          : "Review generated files and incomplete downloads unchanged for at least 30 days.",
                  systemImage: managed ? "lock" : "clock").foregroundStyle(.secondary)
            if report.skipped > 0 {
                Label("\(report.skipped) protected or inaccessible locations skipped.", systemImage: "info.circle")
                    .font(.callout).foregroundStyle(.secondary)
            }
            if report.simulatorUnavailable {
                Label("Simulator inventory unavailable. Check the selected Xcode installation.", systemImage: "info.circle")
                    .font(.callout).foregroundStyle(.secondary)
            }
            if groups.isEmpty {
                ContentUnavailableView(managed ? "No managed data found" : "Nothing eligible for cleanup",
                    systemImage: managed ? "lock" : "checkmark.circle",
                    description: Text("Only recognized items in standard locations are included."))
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(AdvancedStorage.Kind.allCases, id: \.self) { kind in
                            if let entries = groups[kind] {
                                VStack(alignment: .leading, spacing: 5) {
                                    HStack {
                                        Text(kind.rawValue).font(.title3.bold())
                                        if !managed || kind == .preference || kind == .unregistered {
                                            Text("\(kind.confidence.rawValue) confidence")
                                                .font(.callout.weight(.medium)).foregroundStyle(Color.ocean)
                                        }
                                    }
                                    Text(kind.guidance).font(.callout).foregroundStyle(.secondary)
                                        .fixedSize(horizontal: false, vertical: true)
                                }.padding(.top, 16).padding(.bottom, 6)
                                if kind == .app {
                                    ForEach(report.applications) { app in
                                        let all = app.urls.isSubset(of: selection)
                                        HStack {
                                            Text(app.id).bold()
                                            Text(bytes(app.bytes))
                                            Spacer()
                                            Button(all ? "Unmark app" : "Mark app") {
                                                if all { selection.subtract(app.urls) }
                                                else { selection.formUnion(app.urls) }
                                            }.disabled(workspace.locked)
                                        }.padding(.top, 10)
                                        Text(app.verified ? "Signed installation and cache layout verified" : "Recognized cache layout")
                                            .font(.caption).foregroundStyle(.secondary)
                                        Text("Graphics and code may rebuild at launch. Web content may download again.")
                                            .font(.callout)
                                        ForEach(app.entries) { entry in row(entry); Divider() }
                                    }
                                } else {
                                    ForEach(entries) { entry in row(entry); Divider() }
                                }
                            }
                        }
                    }.padding(.horizontal, 16).padding(.bottom, 8)
                }.panel()
            }
            if managed {
                if let xcode = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.dt.Xcode") {
                    Button("Open Xcode") {
                        if !NSWorkspace.shared.open(xcode) { workspace.error = "Couldn’t open Xcode." }
                    }
                }
            } else {
                HStack {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("\(selected.count) selected · \(bytes(selected.reduce(0) { $0 + ($1.bytes ?? 0) })) on disk").font(.headline)
                        Text("Quit affected apps and finish builds and downloads.").foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("Clear") { selection.removeAll() }.disabled(selected.isEmpty)
                    Button("Review Selection…") {
                        workspace.toolRequest = ToolRequest(action: .advanced(selected))
                    }.buttonStyle(.borderedProminent).controlSize(.large).disabled(selected.isEmpty || workspace.locked)
                }
            }
        }
        .onAppear { managed = items.isEmpty && protectedCount > 0 }
    }

    private func row(_ entry: AdvancedStorage.Entry) -> some View {
        HStack(spacing: 12) {
            if let item = entry.selection {
                Toggle("Select \(entry.name)", isOn: Binding(get: { selection.contains(item.url) }, set: { selected in
                    if selected { selection.insert(item.url) } else { selection.remove(item.url) }
                })).toggleStyle(.checkbox).labelsHidden()
            } else {
                Image(systemName: "lock").foregroundStyle(.secondary).accessibilityLabel("Protected")
            }
            VStack(alignment: .leading, spacing: 4) {
                Text(entry.name).font(.headline)
                if let url = entry.url {
                    Text(shortPath(url)).font(.callout).foregroundStyle(.secondary).help(url.path)
                }
            }.lineLimit(1).truncationMode(.middle)
            Spacer()
            if let date = entry.modified {
                Text(date.formatted(date: .abbreviated, time: .omitted)).font(.callout).foregroundStyle(.secondary)
            }
            Text(entry.bytes.map(bytes) ?? "Size unknown").monospacedDigit().fixedSize()
            if let url = entry.url {
                if entry.selection != nil { IgnoreButton(workspace: workspace, url: url) }
                InsightButton(url: url) { .advanced(entry.kind, selection: entry.selection) }
                RevealButton(url: url)
            }
        }.padding(.vertical, 10)
    }
}
