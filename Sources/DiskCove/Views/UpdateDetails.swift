import SwiftUI
import CoveCore

struct ManualUpdateSources: View {
    @Bindable var workspace: Workspace

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Optional sources").font(.headline)
            Toggle("Remember my choices on this Mac", isOn: $workspace.rememberSources)
            Text("Applies only to manual checks here and in Smart Scan. Leave off to forget these choices when you quit.")
            Toggle("Check Mac App Store listings", isOn: $workspace.includeStore)
            Text("Sends up to 96 purchase identifiers to Apple per action. Choose Continue Checking for later purchases. Regional listings can differ from your account.")
            Toggle("Check supported publishers and Sparkle feeds", isOn: $workspace.includePublishers)
            if workspace.publisherApprovalPending {
                Text("Publisher checks are off because the source list changed. Review it below and turn them on again if you agree.")
                    .foregroundStyle(.orange)
            }
            Text("Requests to publishers or GitHub can reveal which apps are installed. Supported apps include \(AppRelease.publisherNames.formatted(.list(type: .and))).")
            Text("Direct installation requires a supported signed package and an eligible copy you own in /Applications or ~/Applications.")
            if workspace.brew.available {
                Toggle("Check Homebrew for in-app updates", isOn: $workspace.includeBrew)
                Text("Runs brew, which can request package metadata online. You choose which updates to install.")
            }
        }
        .toggleStyle(.checkbox).disabled(workspace.locked)
        .fixedSize(horizontal: false, vertical: true)
    }
}

struct SystemUpdateCheck: View {
    let workspace: Workspace
    @State private var showingUpdates = false

    var body: some View {
        let version = ProcessInfo.processInfo.operatingSystemVersion
        HStack(spacing: 12) {
            Image(systemName: "desktopcomputer").font(.title2).foregroundStyle(Color.ocean)
            VStack(alignment: .leading, spacing: 3) {
                Text(verbatim: "macOS \(version.majorVersion).\(version.minorVersion).\(version.patchVersion)").font(.headline)
                if let report = workspace.systemUpdates {
                    HStack(spacing: 5) {
                        if report.items.isEmpty {
                            Text("No updates listed")
                        } else {
                            Button(report.items.count == 1 ? "1 update listed" : "\(report.items.count) updates listed") {
                                showingUpdates = true
                            }.buttonStyle(.link).popover(isPresented: $showingUpdates) {
                                updates(report)
                            }
                        }
                        Text("· \(report.date.formatted(date: .abbreviated, time: .shortened))")
                    }.font(.callout).foregroundStyle(.secondary)
                } else {
                    Text("Check with Apple on request. Install in Settings.")
                        .font(.callout).foregroundStyle(.secondary)
                }
            }
            Spacer()
            Button("Check macOS") {
                workspace.systemUpdates = nil
                workspace.runScan(.updates) { _, progress in
                    progress("Checking Apple software updates", -1)
                    return try SystemUpdateReport.check()
                } receive: { workspace.systemUpdates = $0 }
            }.disabled(workspace.locked).help("Ask Software Update for available updates. TidyBeacon won’t install anything.")
            Button("Settings ↗") {
                let settings = URL(string: "x-apple.systempreferences:com.apple.Software-Update-Settings.extension")!
                if !NSWorkspace.shared.open(settings) {
                    workspace.error = "Open System Settings → General → Software Update."
                }
            }.help("Open Software Update in System Settings")
        }.padding(13).panel(12)
    }

    private func updates(_ report: SystemUpdateReport) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Apple software updates").font(.headline)
            ScrollView {
                VStack(alignment: .leading, spacing: 9) {
                    ForEach(report.items) { item in
                        Divider()
                        Text(verbatim: item.title).fontWeight(.medium)
                        Text(item.restart ? "Version \(item.version) · Restart required" : "Version \(item.version)")
                            .font(.callout).foregroundStyle(.secondary)
                    }
                }
            }.frame(height: min(280, CGFloat(report.items.count) * 75))
            Text("Review and install in System Settings.").foregroundStyle(.secondary)
        }.padding(16).frame(width: 355)
    }
}

struct UpdateWarnings: View {
    let warnings: [String]
    @State private var expanded = false

    var body: some View {
        Button { expanded.toggle() } label: {
            Label(warnings.joined(separator: " "), systemImage: "exclamationmark.triangle")
                .lineLimit(2).multilineTextAlignment(.leading)
            Image(systemName: "chevron.down")
        }.buttonStyle(.plain).font(.callout).foregroundStyle(.secondary)
            .popover(isPresented: $expanded) {
                Text(warnings.joined(separator: "\n\n")).fixedSize(horizontal: false, vertical: true)
                    .padding(16).frame(width: 350)
            }
    }
}

struct UpdateDetails: View {
    let original: UpdateRow
    let workspace: Workspace
    private var row: UpdateRow { workspace.updates?.rows.first { $0.id == original.id } ?? original }
    @Environment(\.dismiss) private var dismiss
    @State private var rechecking = false
    @State private var result: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text(row.app.name).font(.title2.bold()).lineLimit(1)
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 13) {
                    Text(shortPath(row.id)).foregroundStyle(.secondary).textSelection(.enabled)
                    Grid(alignment: .leading, horizontalSpacing: 20, verticalSpacing: 9) {
                        field("Result", row.coverage.rawValue)
                        if let lookup = row.storeLookup {
                            field("App Store · \(lookup.region.uppercased())", lookup.status.rawValue)
                            if let date = lookup.date {
                                field(lookup.scheduled ? "Scheduled lookup" : "Manual lookup", date.formatted())
                            }
                        } else if row.catalog?.status == .appStore {
                            field("App Store", "Unchecked. Review eligibility and Sources, then Check Again.")
                        } else if let date = row.scheduledAt {
                            field("Scheduled comparison", date.formatted())
                        } else if let date = row.manualAt {
                            field("Manual check", date.formatted())
                        }
                        field("Installed", row.app.version.isEmpty ? "Unknown" : row.app.version)
                        if let upgrade = row.upgrade {
                            field("Homebrew", upgrade.latest)
                            field("Compatibility", upgrade.requirements)
                        } else if let update = row.publisherUpgrade {
                            field("Download", "\(bytes(update.bytes)) · \(update.downloadHost)")
                            field("Processor", PublisherUpdate.requiredArchitecture)
                        }
                        if let release = row.release {
                            field(release.source, release.version)
                        } else if row.upgrade == nil, let latest = row.catalog?.latest {
                            field("Public catalog", latest)
                        } else if row.upgrade == nil {
                            field("Latest release", "Not compared")
                        }
                        if let minimum = row.release?.minimumSystem {
                            field("Requires", "macOS \(minimum) or later")
                        }
                    }
                    if !row.incompatible, let reason = row.manualUpdateReason {
                        Label(reason, systemImage: "info.circle")
                            .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                    if let update = row.publisherUpgrade {
                        Label(update.isDiskImage
                              ? "Only the expected app is copied from a verified, read-only disk image. The volume must detach before replacement."
                              : "The signed ZIP and app identity are verified before replacement.", systemImage: "checkmark.shield")
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if row.incompatible {
                        Label("This release requires a newer macOS version.", systemImage: "exclamationmark.triangle")
                            .foregroundStyle(.orange)
                    } else {
                        Text("Availability can vary by release channel, Mac model and region. Confirm compatibility before updating.")
                            .font(.callout).foregroundStyle(.secondary)
                    }
                    if let notes = row.release?.notes, !notes.isEmpty {
                        Divider()
                        Text("Release notes").font(.headline)
                        Text(verbatim: notes).textSelection(.enabled)
                    }
                    HStack {
                        if let url = row.release?.destination ?? row.catalog?.publisherURL {
                            Button(row.release?.source == "App Store" ? "App Store ↗" : "Publisher ↗") { workspace.openUpdate(url, for: row) }
                        }
                        if let url = row.releaseNotes, url != row.release?.destination {
                            Link("Release Notes ↗", destination: url)
                        }
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
            Divider()
            Button("Recheck Installed Version") {
                rechecking = true
                Task {
                    let version = await workspace.verifyHandoffs(including: row.id)
                    result = version.map { "Installed now · \($0)" } ?? "Couldn’t verify this app at the original location."
                    rechecking = false
                }
            }.disabled(rechecking || workspace.locked)
            Text(result ?? "After opening an update source here, TidyBeacon rechecks this app locally for up to ten minutes.")
                .font(.callout).foregroundStyle(.secondary)
        }.padding(22).frame(width: 510, height: 430)
        .onChange(of: row.app.version) { _, new in result = "Installed now · \(new)" }
    }

    private func field(_ title: String, _ value: String) -> some View {
        GridRow {
            Text(title).foregroundStyle(.secondary)
            Text(verbatim: value).monospacedDigit().textSelection(.enabled)
        }
    }
}
