import SwiftUI

struct Sidebar: View {
    let workspace: Workspace
    @State private var expanded: Group? = .storage
    @State private var query = ""
    @FocusState private var finding: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private enum Group: String, CaseIterable {
        case storage = "Storage"
        case applications = "Applications"
        case protection = "Protection"
        case online = "Cloud, web & mail"
        case development = "Development"

        var pages: [Page] {
            switch self {
            case .storage: [.cleanup, .advanced, .space, .downloads, .files, .duplicates, .similar, .trash]
            case .applications: [.uninstaller, .leftovers, .updates, .startup]
            case .protection: [.malware, .integrity, .privacy]
            case .online: [.cloud, .browser, .mail]
            case .development: [.developer, .ai]
            }
        }
    }

    private static let destinations: [Page] = {
        let pages: [Page] = [.overview, .assistant, .monitor] + Group.allCases.flatMap(\.pages) + [.activity, .ignored]
        assert(pages.count == Page.allCases.count && Set(pages) == Set(Page.allCases))
        return pages
    }()

    private var searching: Bool { query.contains { !$0.isWhitespace } }

    private var matches: [Page] {
        let words = query.split(whereSeparator: \.isWhitespace)
        return Self.destinations.filter { page in
            let terms = "\(page.rawValue) \(page.searchTerms)"
            return words.allSatisfy { terms.localizedStandardContains(String($0)) }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 8) {
                Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 36, height: 36)
                    .accessibilityHidden(true)
                Text("DiskCove").font(.system(size: 20, weight: .bold, design: .rounded))
            }.padding(.leading, 5).padding(.top, 16).padding(.bottom, 9)
            search.padding(.bottom, 8)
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
            if !searching {
                row(.overview)
                row(.assistant)
                row(.monitor)
                Divider().padding(.vertical, 6)
                ScrollView {
                    VStack(spacing: 1) {
                        ForEach(Group.allCases, id: \.self) { group in
                            section(group)
                            if expanded == group { ForEach(group.pages) { row($0) } }
                        }
                    }
                }.scrollBounceBehavior(.basedOnSize)
                Divider().padding(.vertical, 5)
                row(.activity)
                row(.ignored)
            } else {
                let results = matches
                ScrollView {
                    VStack(spacing: 1) {
                        if results.isEmpty {
                            Text("No matching tools").font(.headline)
                            Text("Try “cache” or “photos”.").foregroundStyle(.secondary).font(.callout)
                            Button("Show all tools") { resetSearch() }.buttonStyle(.link).padding(.top, 8)
                        } else {
                            ForEach(results) { row($0) }
                        }
                    }.padding(.top, results.isEmpty ? 26 : 0).frame(maxWidth: .infinity)
                }.scrollBounceBehavior(.basedOnSize)
            }
            Button { workspace.openTrash() } label: {
                HStack(spacing: 9) {
                    Image(systemName: "trash").frame(width: 20)
                    Text("Open Trash")
                    Spacer()
                    Image(systemName: "arrow.up.right").font(.caption)
                }.padding(.horizontal, 10).frame(height: 30).contentShape(Rectangle())
            }.buttonStyle(.plain).foregroundStyle(.secondary)
        }
        .padding(.horizontal, 12).padding(.bottom, 12)
        .onChange(of: workspace.page, initial: true) { _, page in reveal(page) }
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
        if let group = Group.allCases.first(where: { $0.pages.contains(page) }) { expanded = group }
    }

    private func select(_ page: Page) {
        if page == .overview { workspace.showingSummary = false }
        if searching {
            if page == .developer { workspace.showingDocker = query.localizedStandardContains("docker") }
            if page == .monitor {
                if ["storage", "trend", "growth", "history"].contains(where: query.localizedStandardContains) { workspace.monitorTab = .storage }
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
        return Button {
            withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.16)) { expanded = open ? nil : group }
        } label: {
            HStack {
                Text(group.rawValue).font(.callout.weight(.semibold))
                Spacer()
                Image(systemName: "chevron.right").font(.caption.bold()).rotationEffect(.degrees(open ? 90 : 0))
            }
            .padding(.horizontal, 11).frame(height: 29).contentShape(Rectangle())
            .foregroundStyle(!open && group.pages.contains(workspace.page) ? Color.ocean : .secondary)
        }.buttonStyle(.plain).accessibilityLabel(group.rawValue).accessibilityValue(open ? "Expanded" : "Collapsed")
    }

    private func row(_ page: Page) -> some View {
        let active = workspace.page == page
        return Button { select(page) } label: {
            HStack(spacing: 9) {
                Image(systemName: page.icon).font(.system(size: 14, weight: .medium))
                    .frame(width: 20).foregroundStyle(active ? .white : .secondary)
                    .accessibilityHidden(true)
                Text(page.rawValue).font(.system(size: 13, weight: active ? .semibold : .medium))
                Spacer(minLength: 0)
                if workspace.busy == page && active { ProgressView().controlSize(.small).accessibilityHidden(true) }
            }
            .padding(.horizontal, 10).frame(height: 28)
            .foregroundStyle(active ? Color.white : .primary)
            .background(active ? Color.ocean : .clear, in: RoundedRectangle(cornerRadius: 8))
            .contentShape(Rectangle())
        }.buttonStyle(.plain).accessibilityAddTraits(active ? .isSelected : [])
    }
}
