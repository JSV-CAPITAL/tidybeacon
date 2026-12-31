import SwiftUI
import CoveCore

struct ContentView: View {
    @Bindable var workspace: Workspace
    let metrics: Metrics
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        @Bindable var beaconUpdates = workspace.beaconUpdates
        HStack(spacing: 0) {
            Sidebar(workspace: workspace)
                .frame(width: 218)
                .background(Color.navigation)
                .disabled(workspace.moving)
            Divider()
            VStack(spacing: 0) {
                header
                if !workspace.locked { RemovalBanner(workspace: workspace) }
                if workspace.busy == workspace.page || workspace.moving {
                    ProgressPanel(workspace: workspace)
                } else {
                    if workspace.page == .duplicates || workspace.page == .similar { SavedDuplicates(workspace: workspace).id(workspace.page) }
                    switch workspace.page {
                    case .overview:
                        if workspace.stoppedPreviewCount > 0 { StoppedCareReview(workspace: workspace) }
                        if let report = workspace.care, workspace.showingSummary {
                            CareSummary(workspace: workspace, report: report, metrics: metrics).id(report.date)
                        } else { Overview(workspace: workspace, metrics: metrics) }
                    case .space: Explorer(workspace: workspace)
                    case .assistant: AssistantView(workspace: workspace, metrics: metrics)
                    case .advanced: AdvancedCleanup(workspace: workspace)
                    case .monitor: Monitor(metrics: metrics, tab: $workspace.monitorTab)
                    case .leftovers: LeftoverReview(workspace: workspace)
                    case .updates: AppUpdates(workspace: workspace)
                    case .browser: BrowserReview(workspace: workspace)
                    case .startup: StartupReview(workspace: workspace, metrics: metrics).id(workspace.maintenance.startupReviewID)
                    case .cloud: CloudReview(workspace: workspace)
                    case .photos: LibraryReview(workspace: workspace)
                    case .ai: AIReview(workspace: workspace)
                    case .malware: MalwareReview(workspace: workspace)
                    case .integrity: IntegrityReview(workspace: workspace)
                    case .privacy: PrivacyReview(workspace: workspace)
                    case .uninstaller: Uninstaller(workspace: workspace)
                    case .developer: DeveloperStorage(workspace: workspace, trends: metrics.trends)
                    case .activity: Activity(workspace: workspace, reserve: metrics.health.reserve)
                    case .ignored: IgnoreReview(workspace: workspace)
                    case .mail: MailReview(workspace: workspace)
                    case .trash: TrashReview(workspace: workspace)
                    default:
                        if let report = workspace.reports[workspace.page] {
                            if [.files, .downloads].contains(report.scope.page) {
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
            .background(Color.canvas)
        }
        .tint(.action)
        .onAppear {
            metrics.start()
            workspace.removals.start(workspace: workspace)
            workspace.maintenance.start(workspace: workspace, metrics: metrics)
        }
        .task {
            _ = try? await workspace.scanner.careDraft()
            _ = try? await workspace.scanner.photoDraft()
        }
        .onChange(of: scenePhase) { if scenePhase == .active { metrics.refresh() } }
        .onChange(of: workspace.moving) { if !workspace.moving { metrics.refresh() } }
        .onChange(of: workspace.page) { workspace.scanNotice = nil }
        .sheet(item: $workspace.careFiles) { review in
            CareFileReview(workspace: workspace, review: review)
        }
        .sheet(isPresented: $workspace.reviewingPhotos) {
            if let scan = workspace.libraryScan, let review = workspace.photoReview {
                LibraryConfirmation(workspace: workspace, scan: scan, review: review)
            }
        }
        .onChange(of: metrics.updated) {
            if workspace.settingGoal || workspace.maintenance.cleanupGoal != nil {
                workspace.maintenance.goalDisk = metrics.disk
            }
        }
        .sheet(isPresented: $workspace.settingGoal, onDismiss: { workspace.planningDrop = nil }) {
            CleanupGoalEditor(workspace: workspace, metrics: metrics)
        }
        .sheet(isPresented: $beaconUpdates.showing) {
            BeaconUpdateView(workspace: workspace)
        }
        .sheet(isPresented: $workspace.showingGuide) {
            WelcomeGuide(workspace: workspace)
        }
        .sheet(item: $workspace.changedExplorerFiles) { result in
            ExplorerSubsetSheet(review: result, action: "Keep Eligible Selection") {
                workspace.explorerSelection = result.current
            }
        }
        .sheet(item: $workspace.plan) { plan in
            Confirmation(plan: plan) { workspace.confirm(plan) }
        }
        .sheet(item: $workspace.toolRequest) { request in
            ToolConfirmation(request: request, updates: workspace.visibleUpdates) { workspace.confirm(request, quitTargets: $0, approveBlocker: $1) }
        }
        .confirmationDialog("Run a new Smart Scan?", isPresented: $workspace.confirmingRescan, titleVisibility: .visible) {
            Button(workspace.requestedQuickScan ? "Run Quick Scan" : "Rescan", role: .destructive) {
                workspace.startSmartScan(replacingSelection: true, quick: workspace.requestedQuickScan)
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("A completed scan replaces your Smart Scan selection. Your files stay in place.")
        }
        .confirmationDialog("Replace your current selection?", isPresented: Binding(
            get: { workspace.pendingReview != nil },
            set: { if !$0 { workspace.pendingReview = nil } }
        ), titleVisibility: .visible, presenting: workspace.pendingReview) { report in
            Button("Continue Current Review") { workspace.page = report.scope.page }
            Button("Replace Selection", role: .destructive) { workspace.review(report, replacingSelection: true) }
            Button("Cancel", role: .cancel) {}
        } message: { report in
            Text("You already selected files in \(report.scope.page.rawValue). Opening these results clears that selection. Your files stay in place.")
        }
        .alert("TidyBeacon", isPresented: Binding(get: { workspace.error != nil }, set: { _ in workspace.error = nil })) {
            Button("OK") { workspace.error = nil }
        } message: { Text(workspace.error ?? "") }
    }

    private func scanNotice(_ notice: Workspace.ScanNotice) -> some View {
        let title = notice.page == .overview ? "Smart Scan" : notice.page.rawValue
        return HStack(spacing: 12) {
            Image(systemName: notice.cancelled ? "stop.circle" : "checkmark.circle.fill")
                .foregroundStyle(notice.cancelled ? Color.secondary : .teal).accessibilityHidden(true)
            Text(notice.cancelled ? "Scan stopped. No files changed." : "\(title) finished")
                .font(.headline).lineLimit(1)
            if !notice.cancelled {
                Button("View Results") { workspace.showResults(notice.page) }
                    .buttonStyle(.borderedProminent)
            }
            Button { workspace.scanNotice = nil } label: { Image(systemName: "xmark") }
                .buttonStyle(.borderless).accessibilityLabel("Dismiss scan message")
        }
        .padding(.horizontal, 16).frame(height: 40)
        .background(.regularMaterial, in: Capsule()).shadow(color: .black.opacity(0.12), radius: 6, y: 2)
        .transition(.opacity)
        .task(id: notice.id) {
            try? await Task.sleep(for: .seconds(notice.cancelled ? 5 : 12))
            if !Task.isCancelled, workspace.scanNotice?.id == notice.id { workspace.scanNotice = nil }
        }
    }

    private var header: some View {
        HStack {
            let summary = workspace.page == .overview && (workspace.showingSummary || workspace.busy == .overview)
            Text(summary ? "Smart Scan" : workspace.page.rawValue).font(.system(size: 26, weight: .semibold))
            Spacer()
            if let notice = workspace.scanNotice {
                scanNotice(notice)
            } else if workspace.page == .overview && summary && !workspace.locked {
                Button("Back to Smart Care") { workspace.showingSummary = false }
                ScanOptions(workspace: workspace)
                let quick = workspace.care?.options.isQuick == true
                Button { workspace.startSmartScan(quick: quick) } label: {
                    Label(quick ? "Refresh Quick Scan" : "Rescan", systemImage: "arrow.clockwise")
                }
            } else if workspace.page == .overview && !summary {
                ScanOptions(workspace: workspace).disabled(workspace.locked)
                Text("Updated \(metrics.updated.formatted(date: .omitted, time: .shortened))")
                    .foregroundStyle(.secondary).font(.callout)
                Button { metrics.refresh() } label: { Image(systemName: "arrow.clockwise").frame(width: 22, height: 22) }
                    .buttonStyle(.borderless).tint(.ocean).accessibilityLabel("Refresh storage").help("Refresh storage")
                Button { workspace.showingGuide = true } label: { Image(systemName: "questionmark.circle").frame(width: 22, height: 22) }
                    .buttonStyle(.borderless).tint(.ocean).disabled(workspace.locked)
                    .accessibilityLabel("TidyBeacon Guide").help("Open TidyBeacon Guide")
            } else if workspace.reviewTool != nil && workspace.care != nil && !workspace.locked && workspace.reports[workspace.page] == nil {
                Button("Back to Smart Scan") { workspace.showResults(.overview) }
            } else if workspace.page == .monitor && workspace.monitorTab != .diagnostics {
                Label("Live", systemImage: "circle.fill").font(.callout.weight(.medium)).foregroundStyle(.green)
            } else if let report = workspace.reports[workspace.page], !workspace.moving && !workspace.scanning {
                if workspace.reviewTool != nil && workspace.care != nil {
                    Button("Smart Scan") { workspace.showResults(.overview) }
                }
                if report.scope != .cleanup && report.scope != .downloads {
                    Button("Change Folder…") { workspace.chooseFolder(workspace.page) }
                }
                Button { workspace.rescan(report) } label: { Label("Rescan", systemImage: "arrow.clockwise") }
            }
        }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.16), value: workspace.scanNotice?.id)
        .frame(height: 46)
        .padding(.top, 6)
        .padding(.bottom, 14)
    }
}


extension View {
    func panel(_ radius: CGFloat = 16) -> some View {
        background(Color.surface, in: RoundedRectangle(cornerRadius: radius))
            .overlay(RoundedRectangle(cornerRadius: radius).strokeBorder(Color.edge, lineWidth: 1))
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
