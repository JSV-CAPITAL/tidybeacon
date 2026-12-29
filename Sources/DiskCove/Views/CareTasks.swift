import SwiftUI
import CoveCore

struct CareUpdates: View {
    let workspace: Workspace

    var body: some View {
        let updates = workspace.eligibleUpgrades
        HStack {
            Text("In-app updates").font(.title2.bold())
            Spacer()
            Button("App Updates") { workspace.openCheck(.updates) }
        }
        Text("Save your work and quit selected apps. Review each installation source before continuing.")
            .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        if updates.isEmpty {
            if workspace.care?.options.includeUpdates != true || !(workspace.includeBrew || workspace.includePublishers) {
                Text("Enable online checks and at least one installation source under Optional checks, then run a new Smart Scan.")
                ScanOptions(workspace: workspace)
            } else {
                Text("No eligible updates in this scan. Check App Updates for details.")
            }
        }
        ForEach(updates) { app in
            Toggle(isOn: membership(app.id, in: \.selectedUpgrades, workspace: workspace)) {
                HStack {
                    VStack(alignment: .leading) {
                        Text(app.name).font(.headline)
                        Text(app.source).font(.callout).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Text("\(app.installed) → \(app.latest)").monospacedDigit()
                }
            }.toggleStyle(.checkbox).padding(14).panel(12)
        }
    }
}

struct CareMaintenance: View {
    @Bindable var workspace: Workspace

    var body: some View {
        let helpers = workspace.eligibleHelpers
        HStack {
            Text("Protection").font(.title2.bold())
            Spacer()
            Button("Malware Scan") { workspace.openCheck(.malware) }
        }
        Toggle("Refresh ClamAV signatures", isOn: $workspace.refreshDefinitions)
            .disabled(!workspace.canRefreshSignatures && !workspace.refreshDefinitions)
        Text(workspace.canRefreshSignatures ? "Contact ClamAV for definitions. This task won’t scan files or quarantine anything." :
                "Set up ClamAV in Malware Scan or wait for the active check to finish.")
            .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        Divider()
        HStack {
            Text("Disable at login").font(.title2.bold())
            Spacer()
            Button("Background Items") { workspace.openCheck(.agents) }
        }
        Text("Select only helpers you recognize. Disabling a helper may stop backups, syncing or other features after your next login. Re-enable it in Background Items.")
            .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        if helpers.isEmpty {
            Text("No editable, enabled user helpers in this scan.").foregroundStyle(.secondary)
        }
        ForEach(helpers) { item in
            Toggle(isOn: membership(item.id, in: \.selectedHelpers, workspace: workspace)) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(item.label).font(.headline)
                    if let program = item.program { Text(program).foregroundStyle(.secondary).help(program) }
                }.lineLimit(1).truncationMode(.middle).frame(maxWidth: .infinity, alignment: .leading)
            }.toggleStyle(.checkbox).padding(14).panel(12)
        }
    }
}

@MainActor private func membership<ID: Hashable>(_ id: ID, in key: ReferenceWritableKeyPath<Workspace, Set<ID>>,
                                                 workspace: Workspace) -> Binding<Bool> {
    Binding(get: { workspace[keyPath: key].contains(id) }, set: { enabled in
        if enabled { workspace[keyPath: key].insert(id) }
        else { workspace[keyPath: key].remove(id) }
    })
}
