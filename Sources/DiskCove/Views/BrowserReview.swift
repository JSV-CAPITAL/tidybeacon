import SwiftUI
import CoveCore

struct BrowserReview: View {
    let workspace: Workspace
    private enum Tab: String, CaseIterable {
        case caches = "Profile Caches"
        case privacy = "Browser Data"
        case recent = "Recent Items"
        case care = "Browser Care"
    }
    @State private var tab = Tab.caches
    @State private var browser = BrowserStorage.Browser.safari
    @State private var revision = 0
    @State private var selected = Set<URL>()
    @State private var profile = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Picker("Privacy review", selection: $tab) {
                    ForEach(Tab.allCases, id: \.self) { Text($0.rawValue) }
                }.labelsHidden().pickerStyle(.segmented).fixedSize().onChange(of: tab) {
                    selected.removeAll()
                    profile = ""
                }
                Spacer()
                if tab == .caches {
                    Button {
                        selected.removeAll()
                        profile = ""
                        revision += 1
                    } label: { Label("Rescan", systemImage: "arrow.clockwise") }
                } else if tab == .privacy {
                    Picker("Browser", selection: $browser) {
                        ForEach(BrowserStorage.supported, id: \.self) { Text($0.name) }
                    }.labelsHidden().frame(width: 165)
                }
            }
            switch tab {
            case .caches: caches
            case .privacy: BrowserData(workspace: workspace, browser: browser).id(browser)
            case .recent: RecentItems(workspace: workspace)
            case .care: browserCare
            }
        }
        .onChange(of: workspace.showingBrowserCare, initial: true) {
            if workspace.showingBrowserCare {
                tab = .care
                workspace.showingBrowserCare = false
            }
        }
    }

    private var browserCare: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Label("Browser Care for Chrome", systemImage: "square.on.square")
                    .font(.title2.bold())
                Text("Group tabs by website or window, pause or resume pages and review duplicate addresses before closing extras. Set an inactivity threshold on Chrome 121 or later.")
                    .foregroundStyle(.secondary)
                VStack(alignment: .leading, spacing: 12) {
                    Text("Set up the optional extension").font(.headline)
                    Text("1. Copy the BrowserExtension folder to a permanent location. Keep the copy there while you use the extension.")
                    if let folder = Bundle.main.url(forResource: "BrowserExtension", withExtension: nil) {
                        Button("Show Extension in Finder") {
                            NSWorkspace.shared.activateFileViewerSelecting([folder])
                        }.buttonStyle(.borderedProminent)
                    } else {
                        Text("Use BrowserExtension from the TidyBeacon source archive.").foregroundStyle(.secondary)
                    }
                    Divider()
                    Text("2. In the Chrome profile you want to use, open chrome://extensions, turn on Developer mode and choose Load unpacked. Select your copy of BrowserExtension.")
                        .textSelection(.enabled)
                    Text("3. Open TidyBeacon Privacy → Browser Care and allow tab access. You can remove access in the same panel.")
                }.frame(maxWidth: .infinity, alignment: .leading).padding(16).panel()
                Label("Save drafts first. Paused pages reload when you return. Active, pinned and audible tabs are protected.", systemImage: "exclamationmark.triangle")
                Label("Tab titles and addresses stay in the extension popup. The Mac app never receives them.", systemImage: "lock")
                    .foregroundStyle(.secondary)
            }.fixedSize(horizontal: false, vertical: true).padding(1)
        }
    }

    @ViewBuilder private var caches: some View {
        Text("Review web and code caches in closed browsers. Select Browser Data for Safari, website storage, cookies and history.")
            .foregroundStyle(.secondary).lineSpacing(2).fixedSize(horizontal: false, vertical: true)
        Inspection(title: "Checking browser cache folders…", load: { [storage = workspace.browsers, ignored = workspace.ignored, snapshot = workspace.reviewTool == .browser ? workspace.care?.browsers : nil, revision] in
            if revision == 0, let snapshot { return snapshot }
            return try storage.scan(ignoring: ignored, isRunning: appIsRunning)
        }) { report in
            if !report.running.isEmpty {
                Label("Quit \(report.running.formatted(.list(type: .and))) and rescan to include open browsers.",
                      systemImage: "pause.circle")
                    .fixedSize(horizontal: false, vertical: true)
            }
            if report.skipped > 0 {
                Label("Skipped \(report.skipped) protected or unreadable locations.", systemImage: "info.circle")
                    .foregroundStyle(.secondary)
            }
            if report.items.isEmpty {
                ContentUnavailableView("No caches ready for review", systemImage: "globe",
                    description: Text("TidyBeacon checks standard Chrome, Chromium, Brave, Edge, Vivaldi and Firefox profiles."))
            } else {
                let visible = report.profiles[profile] ?? report.items
                let picked = report.items.filter { selected.contains($0.url) }
                let hidden = picked.count - visible.filter { selected.contains($0.url) }.count
                Picker("Profile", selection: $profile) {
                    Text("All profiles · \(size(report.items))").tag("")
                    ForEach(report.profiles.keys.sorted(), id: \.self) { name in
                        Text("\(name) · \(size(report.profiles[name] ?? []))")
                    }
                }
                ToolList(workspace: workspace, items: visible, tool: .browser, selection: $selected)
                HStack {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("\(picked.count) selected · \(size(picked))").font(.headline)
                        if hidden > 0 {
                            Text("\(hidden) selected in other profiles").foregroundStyle(.secondary)
                        } else {
                            Text("Sign-ins, history and passwords stay in place.").foregroundStyle(.secondary)
                        }
                    }
                    Spacer()
                    Button("Clear") { selected.removeAll() }.disabled(selected.isEmpty)
                    Button("Review Selection…") {
                        workspace.toolRequest = ToolRequest(action: .browser(picked))
                    }.buttonStyle(.borderedProminent).controlSize(.large).disabled(picked.isEmpty || workspace.locked)
                }
            }
        }.id(revision)
    }

    private func size(_ items: [ToolItem]) -> String {
        if items.isEmpty { return bytes(0) }
        return CleanupOutcome.total(items.map(\.bytes)).map(bytes) ?? "Size unknown"
    }
}

private struct BrowserData: View {
    let workspace: Workspace
    let browser: BrowserStorage.Browser
    @State private var measuring = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Label("\(browser.name) storage", systemImage: "externaldrive").font(.title3.bold())
                        Spacer()
                        Button(measuring ? "Hide Sizes" : "Measure Storage") { measuring.toggle() }
                    }
                    Text("Check local sizes without opening databases. TidyBeacon keeps no record of this review. macOS may ask for access.")
                        .foregroundStyle(.secondary)
                    if measuring {
                        Inspection(title: "Measuring storage…", load: { [storage = workspace.browsers, ignored = workspace.ignored, browser] in
                            try storage.measure(browser, ignoring: ignored)
                        }) { report in
                            Divider()
                            ForEach(report.sizes.keys.sorted(), id: \.self) { label in
                                LabeledContent(label, value: bytes(report.sizes[label] ?? 0)).monospacedDigit()
                            }
                            if report.sizes.isEmpty {
                                Text("No readable stores found in standard locations. Use the controls below to review your data.")
                            } else {
                                Text("Selected stores only. These estimates include shared data and may differ from cleanup savings.")
                                    .font(.callout).foregroundStyle(.secondary)
                            }
                            if report.skipped > 0 {
                                Label("Skipped \(report.skipped) protected, ignored or unavailable locations.", systemImage: "info.circle")
                            }
                        }
                    }
                }.padding(16).panel()
                VStack(alignment: .leading, spacing: 14) {
                    HStack {
                        Text("Manage in \(browser.name)").font(.title3.bold())
                        Spacer()
                        if let guide = browser.guide {
                            Link("Browser Guide ↗", destination: guide)
                        }
                        Button("Open \(browser.name)") { openBrowser() }.buttonStyle(.borderedProminent)
                    }
                    Label("Check the active profile. Clearing cookies may sign you out or remove offline data. Synced history can disappear on other devices.",
                          systemImage: "exclamationmark.triangle")
                    Divider()
                    guidance("Website data and cookies", browser.siteControls, "globe")
                    guidance("Browsing history", browser.historyControls, "clock.arrow.circlepath")
                    guidance("Download history", browser.downloadControls, "arrow.down.circle")
                    if browser.name == "Google Chrome" {
                        Divider()
                        guidance("Optional · TidyBeacon Privacy", "See Browser Care to install the optional extension and review open tabs in Chrome. Site exclusions apply to cookies and cache. History cleanup applies to all sites.", "puzzlepiece.extension")
                    }
                }.padding(16).panel()
            }.padding(1)
        }
    }

    private func guidance(_ title: String, _ detail: String, _ icon: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Label(title, systemImage: icon).font(.headline).foregroundStyle(Color.ocean)
            Text(detail).foregroundStyle(.secondary).textSelection(.enabled)
        }
    }

    private func openBrowser() {
        for id in browser.bundleIDs {
            if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id), NSWorkspace.shared.open(url) { return }
        }
        workspace.error = "Couldn’t open \(browser.name). Check that it’s installed in Applications."
    }
}

private extension BrowserStorage.Browser {
    var guide: URL? {
        switch name {
        case "Safari": URL(string: "https://support.apple.com/guide/safari/manage-cookies-sfri11471/mac")
        case "Firefox": URL(string: "https://support.mozilla.org/en-US/kb/delete-browsing-search-download-history-firefox")
        case "Vivaldi": URL(string: "https://help.vivaldi.com/desktop/tools/delete-browsing-data/")
        case "Microsoft Edge": URL(string: "https://support.microsoft.com/en-us/edge/view-and-delete-browser-history-in-microsoft-edge")
        case "Brave": URL(string: "https://support.brave.app/hc/en-us/articles/360048833872-How-Do-I-Clear-Cookies-And-Site-Data-In-Brave")
        default: URL(string: "https://support.google.com/chrome/answer/2392709?co=GENIE.Platform%3DDesktop")
        }
    }

    var siteControls: String {
        switch name {
        case "Safari": "Settings → Privacy → Manage Website Data. Select only sites to remove. This can also affect other apps."
        case "Firefox": "Settings → Privacy & Security → Cookies and Site Data → Manage Data. Select sites, remove the selection and save."
        case "Vivaldi": "Settings → Privacy → Cookies → Show Saved Cookies. Search by domain and review the matches before removing any."
        case "Microsoft Edge": "Settings → Privacy, search, and services → Cookies → See all cookies and site data. Search for a site to remove."
        case "Brave": "Enter brave://settings/content/all in the address bar. Search for a site and remove only its data."
        default: "Settings → Privacy and security → Third-party cookies → See all site data and permissions. Search for a site to remove."
        }
    }

    var historyControls: String {
        if self == .safari {
            return "History → Clear History. Choose the time range and check the profile. Safari also clears related data, including download records."
        }
        if firefox {
            return "History → Clear Recent History. Choose a time range. Review the combined browsing and download history option before clearing."
        }
        return "Press Shift-Command-Delete. Choose the time range and browsing history. Uncheck passwords, autofill and anything else to keep."
    }

    var downloadControls: String {
        if self == .safari {
            return "Open the Downloads list and choose Clear. In Settings → General, choose when Safari removes entries automatically."
        }
        if firefox { return "Open Downloads and select Clear Downloads. Avoid Delete File if you want to keep the file." }
        return "Press Shift-Command-Delete, choose the time range and select only download history to keep downloaded files."
    }
}

private struct RecentItems: View {
    let workspace: Workspace
    @State private var apps = false
    @State private var reviewing = false
    @State private var days = 7

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label("Apple menu → Recent Items", systemImage: "clock").font(.title3.bold())
                Spacer()
                Link("Apple Guide ↗", destination: URL(string: "https://support.apple.com/guide/mac-help/mchlp2724/mac")!)
            }
            Text("Review documents, apps and servers there. Clear Menu removes the shortcuts together. For an app’s own list, look under File → Open Recent.")
                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }.padding(16).panel()
        HStack {
            Picker("Review", selection: $apps) {
                Text("Documents").tag(false)
                Text("Applications").tag(true)
            }.labelsHidden().pickerStyle(.segmented).fixedSize().onChange(of: apps) { reviewing = false }
            Picker("Last used", selection: $days) {
                Text("Past day").tag(1)
                Text("Past week").tag(7)
                Text("Past 30 days").tag(30)
            }.labelsHidden().frame(width: 140)
            Spacer()
            Button(reviewing ? "Hide Results" : "Check Spotlight") { reviewing.toggle() }
        }
        Text(apps
            ? "Review third-party apps in Applications. Spotlight dates can be missing and differ from the Apple menu. Results stay in memory only."
            : "Review local files directly in Documents. macOS may ask for access. Spotlight dates can differ from the Apple menu. Results stay in memory only.")
            .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        if reviewing {
            Inspection(title: "Checking last-used dates…", load: { [applications = workspace.applications, scanner = workspace.scanner, apps] in
                if apps { return try applications.triage(measure: false, ignoring: scanner.ignored).lastUsed }
                return try scanner.recentDocuments()
            }) { dates in
                let cutoff = Date.now.addingTimeInterval(-Double(days) * 86_400)
                let items = dates.filter { $0.value >= cutoff }.sorted { $0.value > $1.value }
                if items.isEmpty {
                    ContentUnavailableView("No recent Spotlight dates found", systemImage: "calendar.badge.clock",
                        description: Text("Check the time range and Ignore List. Spotlight coverage varies by folder."))
                } else {
                    List(items, id: \.key) { url, date in
                        HStack(spacing: 12) {
                            Text(url.lastPathComponent).lineLimit(1).truncationMode(.middle).help(url.path)
                            Spacer()
                            Text(date.formatted(date: .abbreviated, time: .shortened)).foregroundStyle(.secondary)
                            RevealButton(url: url)
                        }.padding(.vertical, 4)
                    }.listStyle(.bordered)
                }
            }
        } else {
            ContentUnavailableView("Review last-used dates", systemImage: "magnifyingglass",
                description: Text("Check Spotlight to see matches. TidyBeacon can’t clear the Spotlight index."))
        }
    }
}
