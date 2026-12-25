import SwiftUI
import CoveCore

struct ContentView: View {
    @Bindable var workspace: Workspace
    let metrics: Metrics
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        HStack(spacing: 0) {
            Sidebar(workspace: workspace)
                .frame(width: 210)
                .background(.regularMaterial)
                .disabled(workspace.moving)
            Divider()
            VStack(spacing: 0) {
                header
                if workspace.busy == workspace.page || workspace.moving {
                    ProgressPanel(workspace: workspace)
                } else {
                    switch workspace.page {
                    case .overview:
                        if let report = workspace.smart, workspace.showingSummary {
                            SmartSummary(workspace: workspace, report: report)
                        } else { Overview(workspace: workspace, metrics: metrics) }
                    case .monitor: Monitor(metrics: metrics, tab: $workspace.monitorTab)
                    case .leftovers: LeftoverReview(workspace: workspace)
                    case .updates: AppUpdates(workspace: workspace)
                    case .browser: BrowserReview(workspace: workspace)
                    case .startup: StartupReview(workspace: workspace)
                    case .cloud: CloudReview(workspace: workspace)
                    case .ai: AIReview(workspace: workspace)
                    case .integrity: IntegrityReview(workspace: workspace)
                    case .privacy: PrivacyReview(workspace: workspace)
                    case .uninstaller: Uninstaller(workspace: workspace)
                    case .developer: DeveloperStorage(workspace: workspace)
                    case .activity: Activity(workspace: workspace)
                    case .ignored: IgnoreReview(workspace: workspace)
                    case .mail: MailReview(workspace: workspace)
                    case .trash: TrashReview(workspace: workspace)
                    default:
                        if let report = workspace.reports[workspace.page] {
                            if case .space(let root) = report.scope {
                                Explorer(report: report, root: root, ignored: workspace.ignored).id(report.date)
                            } else if [.files, .downloads].contains(report.scope.page) {
                                FileReview(workspace: workspace, report: report).id(report.date)
                            } else if case .similar = report.scope {
                                SimilarReview(workspace: workspace, report: report).id(report.date)
                            } else {
                                Review(workspace: workspace, report: report).id(report.date)
                            }
                        } else {
                            StartPanel(workspace: workspace)
                        }
                    }
                }
            }
            .id([.files, .downloads].contains(workspace.page) ? nil : workspace.ignored)
            .padding(.horizontal, 30)
            .padding(.bottom, 26)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(Color(nsColor: .controlBackgroundColor).opacity(0.55))
        }
        .tint(.ocean)
        .onAppear { metrics.start() }
        .onChange(of: scenePhase) { if scenePhase == .active { metrics.refresh() } }
        .onChange(of: workspace.moving) { if !workspace.moving { metrics.refresh() } }
        .sheet(item: $workspace.plan) { plan in
            Confirmation(plan: plan) { workspace.confirm(plan) }
        }
        .sheet(item: $workspace.toolRequest) { request in
            ToolConfirmation(request: request) { workspace.confirm(request) }
        }
        .alert("DiskCove", isPresented: Binding(get: { workspace.error != nil }, set: { _ in workspace.error = nil })) {
            Button("OK") { workspace.error = nil }
        } message: { Text(workspace.error ?? "") }
    }

    private var header: some View {
        HStack {
            let summary = workspace.page == .overview && (workspace.showingSummary || workspace.busy == .overview)
            Text(summary ? "Smart Scan" : workspace.page.rawValue).font(.system(size: 26, weight: .bold))
            Spacer()
            if workspace.page == .overview && summary && !workspace.locked {
                Button("Back to Overview") { workspace.showingSummary = false }
                Button { workspace.startSmartScan() } label: { Label("Rescan", systemImage: "arrow.clockwise") }
            } else if workspace.page == .overview && !summary {
                Text("Updated \(metrics.updated.formatted(date: .omitted, time: .shortened))")
                    .foregroundStyle(.secondary).font(.callout)
                Button { metrics.refresh() } label: { Image(systemName: "arrow.clockwise").frame(width: 22, height: 22) }
                    .buttonStyle(.borderless).accessibilityLabel("Refresh storage").help("Refresh storage")
            } else if workspace.page == .monitor {
                Label("Live", systemImage: "circle.fill").font(.callout.weight(.medium)).foregroundStyle(.green)
            } else if let report = workspace.reports[workspace.page], !workspace.moving && !workspace.scanning {
                if report.scope != .cleanup && report.scope != .downloads {
                    Button("Change Folder…") { workspace.chooseFolder(workspace.page) }
                }
                Button { workspace.start(report.scope) } label: { Label("Rescan", systemImage: "arrow.clockwise") }
            }
        }
        .frame(height: 46)
        .padding(.top, 6)
        .padding(.bottom, 14)
    }
}

private struct Sidebar: View {
    let workspace: Workspace
    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 7) {
                Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 42, height: 42)
                Text("DiskCove").font(.system(size: 20, weight: .bold, design: .rounded))
            }
            .padding(.leading, 3).padding(.top, 18).padding(.bottom, 8)
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 1) {
                        row(.overview)
                        row(.monitor)
                        section("Storage")
                        row(.downloads)
                        ForEach(Page.tools) { row($0) }
                        row(.files)
                        row(.similar)
                        row(.cloud)
                        row(.browser)
                        row(.mail)
                        row(.ai)
                        row(.trash)
                        section("Tools")
                        row(.integrity)
                        row(.privacy)
                        row(.startup)
                        row(.updates)
                        row(.uninstaller)
                        row(.leftovers)
                        row(.developer)
                    }
                }
                .scrollBounceBehavior(.basedOnSize)
                .onChange(of: workspace.page) { proxy.scrollTo(workspace.page) }
            }
            row(.ignored)
            row(.activity)
            Divider().padding(.vertical, 4)
            Button { workspace.openTrash() } label: {
                HStack(spacing: 11) {
                    Image(systemName: "trash").frame(width: 20)
                    Text("Open Trash")
                    Spacer()
                    Image(systemName: "arrow.up.right").font(.caption)
                }.padding(.horizontal, 12).frame(height: 36).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 13).padding(.bottom, 12)
    }

    private func section(_ title: String) -> some View {
        Text(title).font(.callout.weight(.semibold)).foregroundStyle(.secondary)
            .padding(.leading, 12).padding(.top, 9).padding(.bottom, 3)
    }

    private func row(_ page: Page) -> some View {
        let active = workspace.page == page
        return Button { workspace.page = page } label: {
            HStack(spacing: 11) {
                Image(systemName: page.icon).font(.system(size: 15, weight: .medium))
                    .frame(width: 20).foregroundStyle(active ? .white : .secondary)
                    .accessibilityHidden(true)
                Text(page.rawValue).font(.system(size: 14, weight: active ? .semibold : .medium))
                Spacer(minLength: 0)
                if workspace.busy == page { ProgressView().controlSize(.small) }
            }
            .padding(.horizontal, 12).frame(height: 29)
            .foregroundStyle(active ? Color.white : .primary)
            .background(active ? Color.ocean : .clear, in: RoundedRectangle(cornerRadius: 10))
            .contentShape(Rectangle())
        }.buttonStyle(.plain).accessibilityAddTraits(active ? .isSelected : []).id(page)
    }
}

extension View {
    func panel(_ radius: CGFloat = 16) -> some View {
        background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: radius))
            .overlay(RoundedRectangle(cornerRadius: radius).stroke(.primary.opacity(0.10), lineWidth: 1))
    }
}

struct TileIcon: View {
    let page: Page
    var body: some View {
        Image(systemName: page.icon)
            .font(.system(size: 20, weight: .medium)).foregroundStyle(page.color)
            .frame(width: 40, height: 40)
            .background(page.color.opacity(0.12), in: RoundedRectangle(cornerRadius: 12))
    }
}
