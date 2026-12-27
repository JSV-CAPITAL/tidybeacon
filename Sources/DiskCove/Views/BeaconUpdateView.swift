import SwiftUI
import CoveCore

struct BeaconUpdateView: View {
    let workspace: Workspace
    @State private var confirm = false
    @State private var rollback = false

    var body: some View {
        @Bindable var updates = workspace.beaconUpdates
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                TileIcon(page: .updates)
                VStack(alignment: .leading, spacing: 3) {
                    Text("TidyBeacon Updates").font(.title2.bold())
                    Text("Installed · \(updates.version)").foregroundStyle(.secondary)
                }
                Spacer()
                Button("Done") { updates.showing = false }.keyboardShortcut(.cancelAction)
                    .disabled(updates.installing)
            }
            Divider()
            if updates.localBuild {
                Label("Local build", systemImage: "hammer").font(.headline)
                Text("This copy has no signed update source. No check was sent. Build the next version from trusted source and reopen it to upgrade.")
                Text("Keep the same macOS account to retain your settings, cleanup history and recovery records.")
                    .foregroundStyle(.secondary)
            } else if updates.installing {
                ProgressView(rollback ? "Verifying the previous copy…" : "Downloading and verifying the update…")
            } else {
                if updates.checking {
                    ProgressView("Checking TidyBeacon and the signed release…")
                } else if let error = updates.error {
                    Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                } else if let release = updates.offer?.release {
                    Text("Version \(release.version) · \(bytes(Int64(release.bytes)))").font(.headline)
                    ScrollView {
                        Text(verbatim: release.notes).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                    }.frame(maxHeight: 160)
                    Button("Install Update…") { rollback = false; confirm = true }
                        .buttonStyle(.borderedProminent).disabled(workspace.maintenance.protection.refreshing)
                } else if updates.source != nil {
                    Label("This version matches the signed release.", systemImage: "checkmark.circle")
                }
                Toggle("Check daily while TidyBeacon is running", isOn: $updates.automatic)
                Text("Checks contact the publisher. Installation and rollback always require confirmation.")
                    .font(.callout).foregroundStyle(.secondary)
                if let message = updates.recoveryIssue {
                    Label(message, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                }
                HStack {
                    Button("Check Again") { updates.check() }.disabled(updates.checking)
                    if let previous = updates.previous {
                        Button("Restore \(previous)…") { rollback = true; confirm = true }
                            .disabled(updates.checking || workspace.maintenance.protection.refreshing)
                    }
                    Spacer()
                    if let url = updates.source?.backups, FileManager.default.fileExists(atPath: url.path) {
                        Button("Show Backups") { NSWorkspace.shared.activateFileViewerSelecting([url]) }
                    }
                }
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .padding(22).frame(width: 520).interactiveDismissDisabled(updates.installing)
        .alert(rollback ? "Restore the previous TidyBeacon?" : "Install the verified update?", isPresented: $confirm) {
            Button("Cancel", role: .cancel) {}
            Button(rollback ? "Restore and Quit" : "Install and Quit") {
                updates.apply(rollback: rollback, workspace: workspace)
            }
        } message: {
            Text("TidyBeacon will exchange the app bundles, keep the displaced copy in Application Support and quit. Reopen TidyBeacon from Applications. Unsaved selections will close. Your saved data stays in place.")
        }
    }
}
