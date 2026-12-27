import SwiftUI

struct Sidebar: View {
    let workspace: Workspace
    @State private var expanded: Group?
    @State private var query = ""
    @FocusState private var finding: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private enum Group: String, CaseIterable {
        case home = "Smart Care", cleanup = "Cleanup", protection = "Protection", performance = "Performance"
        case applications = "Applications", storage = "Storage", development = "Developer"

        var primary: Page {
            switch self {
            case .home: .overview
            case .cleanup: .cleanup
            case .protection: .malware
            case .performance: .monitor
            case .applications: .uninstaller
            case .storage: .space
            case .development: .developer
            }
        }

        var children: [Page] {
            switch self {
            case .home: [.assistant]
            case .cleanup: [.advanced, .mail, .trash]
            case .protection: [.integrity, .privacy, .browser]
            case .performance: [.startup]
            case .applications: [.updates, .leftovers]
            case .storage: [.downloads, .files, .duplicates, .similar, .photos, .cloud]
            case .development: [.ai]
            }
        }

        var pages: [Page] { [primary] + children }
    }

    private static let destinations: [Page] = {
        let pages = Group.allCases.flatMap(\.pages) + [.activity, .ignored]
        assert(pages.count == Page.allCases.count && Set(pages) == Set(Page.allCases))
        return pages
    }()

    private var searching: Bool { query.contains { !$0.isWhitespace } }
    private var matches: [Page] {
        let words = query.split(whereSeparator: \.isWhitespace)
        let matches = Self.destinations.filter { page in
            let group = Group.allCases.first { $0.primary == page }
            let terms = "\(group?.rawValue ?? "") \(page.rawValue) \(page.searchTerms)"
            return words.allSatisfy { terms.localizedStandardContains($0) }
        }
        // Favor the tool name and its first search term over incidental matches.
        let term = words.joined(separator: " ")
        func rank(_ page: Page) -> Int {
            if page.rawValue.localizedStandardContains(term) { return 0 }
            return page.searchTerms.hasPrefix(term.lowercased()) ? 1 : 2
        }
        return matches.sorted { rank($0) < rank($1) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 7) {
                Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 38, height: 38)
                    .accessibilityHidden(true)
                Text("TidyBeacon").font(.system(size: 19, weight: .semibold))
            }.padding(.leading, 2).padding(.top, 13)
            search.padding(.bottom, 5)
            if let busy = workspace.busy, workspace.page != busy {
                Button { select(busy) } label: {
                    HStack(spacing: 9) {
                        ProgressView().controlSize(.small).accessibilityHidden(true)
                        Text("View active scan").font(.callout.weight(.medium))
                        Spacer()
                        Image(systemName: "arrow.right").font(.caption)
                    }.padding(.horizontal, 10).frame(height: 30)
                        .background(Color.ocean.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
                }.buttonStyle(.plain).help(workspace.phase)
            }
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 4) {
                        if searching {
                            if matches.isEmpty {
                                Text("No matching tools").font(.headline)
                                Text("Try “cache” or “photos”.").foregroundStyle(.secondary)
                                Button("All tools") { resetSearch() }.buttonStyle(.link)
                            } else {
                                ForEach(matches) { page in row(page) }
                            }
                        } else {
                            ForEach(Group.allCases, id: \.self) { group in
                                section(group)
                                if expanded == group {
                                    ForEach(group.rawValue == group.primary.rawValue ? group.children : group.pages) { page in
                                        row(page, nested: true)
                                    }
                                }
                            }
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading)
                }
                .scrollBounceBehavior(.basedOnSize)
                .onChange(of: workspace.page) { _, page in
                    reveal(page)
                    proxy.scrollTo(page)
                }
            }
            Divider()
            VStack(spacing: 1) {
                row(.activity)
                row(.ignored)
                HStack {
                    Button { workspace.openTrash() } label: {
                        Label("Open Trash", systemImage: "trash")
                    }.buttonStyle(.plain)
                    Spacer()
                    SettingsLink { Image(systemName: "gearshape").frame(width: 28, height: 28) }
                        .buttonStyle(.plain).accessibilityLabel("Settings").help("Appearance and menu bar")
                }.foregroundStyle(.secondary).padding(.leading, 12).padding(.trailing, 4)
            }
        }
        .padding(.horizontal, 13).padding(.bottom, 12)
        .onAppear { reveal(workspace.page) }
    }

    private var search: some View {
        HStack(spacing: 6) {
            Button { finding = true } label: { Image(systemName: "magnifyingglass") }
                .buttonStyle(.plain).foregroundStyle(.secondary).accessibilityLabel("Find a tool")
                .keyboardShortcut("f")
            TextField("Find a tool", text: $query).textFieldStyle(.plain).focused($finding)
                .onSubmit { if searching, let first = matches.first { select(first) } }
                .onExitCommand { resetSearch() }
            if !searching {
                Text("⌘F").foregroundStyle(.secondary).font(.caption).accessibilityHidden(true)
            } else {
                Button { resetSearch() } label: { Image(systemName: "xmark.circle.fill") }
                    .buttonStyle(.plain).foregroundStyle(.secondary).accessibilityLabel("Clear search")
            }
        }
        .padding(.horizontal, 9).frame(height: 30)
        .background(.primary.opacity(0.07), in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(finding ? Color.ocean : .clear))
    }

    private func resetSearch() {
        query = ""
        finding = false
    }

    private func reveal(_ page: Page) {
        resetSearch()
        expanded = Group.allCases.first { $0.pages.contains(page) }
    }

    private func select(_ page: Page) {
        if page == .overview {
            workspace.showingSummary = false
            if workspace.care != nil && ["coverage", "retry"].contains(where: query.localizedStandardContains) {
                workspace.showingSummary = true
                workspace.showingCoverage = true
            } else if wantsPlan {
                workspace.settingGoal = !workspace.locked
            }
        }
        if page == .activity {
            workspace.showingRecovery = wantsRecovery
        }
        if searching {
            if page == .developer {
                workspace.showingDocker = query.localizedStandardContains("docker")
                workspace.showingEnvironments = ["vm", "colima", "lima", "worktree", "environment"].contains(where: query.localizedStandardContains)
            }
            if page == .browser {
                workspace.showingBrowserCare = ["browser care", "tab"].contains(where: query.localizedStandardContains)
            }
            if page == .monitor {
                if ["disk health", "diagnos", "apfs", "snapshot", "smart status", "purgeable", "time machine"].contains(where: query.localizedStandardContains) { workspace.monitorTab = .diagnostics }
                else if ["device", "accessor", "external", "eject"].contains(where: query.localizedStandardContains) { workspace.monitorTab = .devices }
                else if ["incident", "response", "unresponsive", "write", "running app"].contains(where: query.localizedStandardContains) { workspace.monitorTab = .apps }
                else if ["storage", "trend", "growth", "history"].contains(where: query.localizedStandardContains) { workspace.monitorTab = .storage }
                else if query.localizedStandardContains("network") { workspace.monitorTab = .network }
                else if query.localizedStandardContains("health") || query.localizedStandardContains("alert") { workspace.monitorTab = .health }
                else if query.localizedStandardContains("apps") { workspace.monitorTab = .apps }
                else { workspace.monitorTab = .system }
            }
        }
        if workspace.page == page { reveal(page) } else { workspace.page = page }
    }

    private func section(_ group: Group) -> some View {
        let open = expanded == group
        let active = group.pages.contains(workspace.page)
        return HStack(spacing: 0) {
            Button {
                select(group.primary)
                expanded = group
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: group.primary.icon).font(.system(size: 15, weight: .medium))
                        .frame(width: 19).accessibilityHidden(true)
                    Text(group.rawValue).font(.system(size: 13, weight: active ? .semibold : .medium))
                    Spacer(minLength: 0)
                }.padding(.leading, 11).frame(height: 37).contentShape(Rectangle())
            }
            .accessibilityAddTraits(active ? .isSelected : [])
            .help("Open \(group.primary.rawValue)")
            Button {
                withAnimation(reduceMotion ? nil : .easeOut(duration: 0.16)) { expanded = open ? nil : group }
            } label: {
                Image(systemName: "chevron.right").font(.system(size: 10, weight: .semibold))
                    .rotationEffect(.degrees(open ? 90 : 0)).opacity(0.75)
                    .frame(width: 31, height: 37).contentShape(Rectangle())
            }
            .accessibilityLabel("\(group.rawValue) tools").accessibilityValue(open ? "Expanded" : "Collapsed")
        }
        .buttonStyle(.plain)
        .foregroundStyle(active ? Color.ocean : .primary)
        .background(active ? Color.ocean.opacity(0.12) : .clear, in: RoundedRectangle(cornerRadius: 9))
    }

    private var wantsPlan: Bool { searching && ["plan", "goal", "free up"].contains(where: query.localizedStandardContains) }
    private var wantsRecovery: Bool { searching && ["recover", "undo", "restore", "put back"].contains(where: query.localizedStandardContains) }

    private func searchTitle(_ page: Page) -> String {
        if page == .activity && wantsRecovery { return "Recovery Center" }
        if page == .overview && wantsPlan { return "Cleanup Planner" }
        return page.rawValue
    }

    private func row(_ page: Page, nested: Bool = false) -> some View {
        let active = workspace.page == page
        return Button { select(page) } label: {
            HStack(spacing: 9) {
                if nested {
                    Circle().fill(active ? Color.ocean : .secondary.opacity(0.42))
                        .frame(width: 5, height: 5).padding(.leading, 9)
                } else {
                    Image(systemName: page.icon).frame(width: 20).accessibilityHidden(true)
                }
                Text(searchTitle(page)).font(.system(size: nested ? 12 : 13, weight: active ? .semibold : .regular))
                Spacer(minLength: 0)
                if workspace.busy == page { ProgressView().controlSize(.small).accessibilityHidden(true) }
            }
            .padding(.horizontal, 10).frame(height: nested ? 27 : 32)
            .foregroundStyle(active ? Color.ocean : nested ? .secondary : .primary)
            .contentShape(Rectangle())
        }.buttonStyle(.plain).accessibilityAddTraits(active ? .isSelected : []).id(page)
    }
}
