import SwiftUI
import CoveCore

struct PrivacyReview: View {
    @Bindable var workspace: Workspace
    @State private var revision = 0
    @State private var category: PrivacyCategory?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("Declared permissions").font(.title2.bold())
                Spacer()
                Button("Privacy & Security…") { settings(category) }
                Button { revision += 1 } label: { Label("Rescan", systemImage: "arrow.clockwise") }
            }
            Text("These are reasons apps give for requesting access. Check System Settings to see your actual choices. A reset clears a previous approval or denial so the app can ask again.")
                .foregroundStyle(.secondary).lineSpacing(2).fixedSize(horizontal: false, vertical: true)
            Inspection(title: "Reading app privacy descriptions…", load: { [privacy = workspace.privacy, ignored = workspace.ignored] in
                try privacy.scan(ignoring: ignored)
            }) { report in
                let matches = report.declarations.filter { entry in
                    let query = workspace.privacySearch
                    return (category == nil || entry.category == category) &&
                        (query.isEmpty || entry.app.name.localizedCaseInsensitiveContains(query)
                            || entry.app.bundleID.localizedCaseInsensitiveContains(query))
                }
                HStack(spacing: 12) {
                    TextField("Search apps or bundle IDs", text: $workspace.privacySearch)
                        .textFieldStyle(.roundedBorder)
                    Picker("Permission", selection: $category) {
                        Text("All permissions").tag(nil as PrivacyCategory?)
                        ForEach(PrivacyCategory.allCases, id: \.self) { kind in
                            Text(kind.rawValue).tag(Optional(kind))
                        }
                    }.labelsHidden().frame(width: 202)
                    InventoryButton(coverage: report.inventory)
                    Button("Clear") {
                        workspace.privacySearch = ""
                        category = nil
                    }.disabled(category == nil && workspace.privacySearch.isEmpty)
                }
                if matches.isEmpty {
                    ContentUnavailableView("No matching declarations", systemImage: "hand.raised",
                        description: Text("Some permissions have no description in the app’s main property list. Check Privacy & Security for other access."))
                } else {
                    ScrollView {
                        LazyVStack(spacing: 0) {
                            ForEach(matches) { declaration in
                                row(declaration)
                                Divider()
                            }
                        }.padding(.horizontal, 16)
                    }.panel()
                }
                Text("\(report.scanned) apps checked · \(report.skipped) skipped · \(matches.count) declarations shown")
                    .font(.callout).foregroundStyle(.secondary)
            }.id(revision)
        }
    }

    private func row(_ declaration: PrivacyDeclaration) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 12) {
                AppTitle(app: declaration.app)
                Spacer()
                Button { settings(declaration.category) } label: {
                    Label(declaration.category.rawValue, systemImage: "arrow.up.forward")
                }.buttonStyle(.link).help("Open Privacy & Security in System Settings")
                RevealButton(url: declaration.app.url)
            }
            VStack(alignment: .leading, spacing: 8) {
                Text(verbatim: declaration.purpose).font(.callout).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                if let reason = declaration.blocked {
                    Label(reason, systemImage: "info.circle").font(.callout).foregroundStyle(.secondary)
                } else {
                    Button("Reset Permission…") {
                        workspace.toolRequest = ToolRequest(action: .privacy(declaration))
                    }.disabled(workspace.locked).accessibilityHint("\(declaration.app.name), \(declaration.category.rawValue)")
                }
            }.padding(.leading, 51)
        }.padding(.vertical, 14)
    }

    private func settings(_ category: PrivacyCategory?) {
        var target = "x-apple.systempreferences:com.apple.preference.security"
        if let category { target += "?" + category.settingsPane }
        guard let url = URL(string: target), NSWorkspace.shared.open(url) else {
            workspace.error = "Open System Settings → Privacy & Security and select the permission to review."
            return
        }
    }
}

private extension PrivacyCategory {
    var settingsPane: String {
        switch self {
        case .camera: "Privacy_Camera"
        case .microphone: "Privacy_Microphone"
        case .contacts: "Privacy_Contacts"
        case .calendars: "Privacy_Calendars"
        case .reminders: "Privacy_Reminders"
        case .photos, .photosAdd: "Privacy_Photos"
        case .location: "Privacy_LocationServices"
        case .bluetooth: "Privacy_Bluetooth"
        case .automation: "Privacy_Automation"
        case .localNetwork: "Privacy_LocalNetwork"
        case .speech: "Privacy_SpeechRecognition"
        case .desktop, .documents, .downloads, .removableVolumes, .networkVolumes: "Privacy_FilesAndFolders"
        }
    }
}
