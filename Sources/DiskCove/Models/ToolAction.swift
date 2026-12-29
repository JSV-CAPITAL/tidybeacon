import AppKit
import CoveCore

struct ToolRequest: Identifiable, Sendable {
    let id = UUID()
    let action: Action
    var retry: Retry? = nil

    struct Retry: Sendable {
        let group: CleanupRetry
        let remaining: Bool
        let blocker: CleanupBlocker?
        var total: Int { group.count }
        let reviewed: Int
        let smartFolders: [URL]?
    }

    enum Action: Sendable {
        case smart(CarePlan)
        case retryFiles(TrashPlan, smart: Bool)
        case uninstall(InstalledApp, Set<URL>)
        case leftovers([ToolItem])
        case browser([ToolItem])
        case startup(StartupItem, enabled: Bool)
        case cloud([CloudFile])
        case ai([ToolItem])
        case mail([ToolItem])
        case restore([TrashRecovery])
        case manageApps(AppPlan)
        case privacy(PrivacyDeclaration)
        case upgrade(UpdateQueue)
        case xcode([ToolItem])
        case advanced([ToolItem])
        case docker(DockerReport)
    }

    func conflicts(with ignored: IgnoreList) -> Bool {
        switch action {
        case .smart(let plan): plan.conflicts(with: ignored)
        case .retryFiles(let plan, _):
            plan.files.contains { ignored.overlaps($0.url) } || plan.keepers.values.contains { ignored.overlaps($0.url) }
        case .uninstall(let app, let extras):
            ignored.overlaps(app.url) || extras.contains(where: ignored.overlaps)
        case .leftovers(let items), .ai(let items), .browser(let items), .xcode(let items), .mail(let items), .advanced(let items):
            items.contains { ignored.overlaps($0.url) }
        case .cloud(let files): files.contains { ignored.contains($0.url) }
        case .restore(let files): files.contains { $0.isIgnored(by: ignored) }
        case .manageApps(let plan): plan.conflicts(with: ignored)
        case .startup, .privacy, .upgrade, .docker: false
        }
    }

    var progress: String {
        switch action {
        case .smart: "Preparing selected tasks"
        case .retryFiles: "Rechecking skipped files before moving to Trash"
        case .uninstall(let app, _): "Checking and uninstalling \(app.name)"
        case .leftovers: "Rechecking apps and moving selected leftovers to Trash"
        case .browser: "Rechecking browsers and moving selected caches to Trash"
        case .startup: "Verifying and changing the startup setting"
        case .cloud: "Checking sync status and removing local downloads"
        case .ai: "Checking AI files and moving the selection to Trash"
        case .mail: "Checking Mail downloads and moving the selection to Trash"
        case .restore: "Checking items in Trash and their original locations"
        case .manageApps(let plan):
            if plan.isLeftovers { "Rechecking removed apps and their files" }
            else if plan.isReset { "Checking selected app data and resetting settings" }
            else { "Checking and uninstalling apps" }
        case .privacy(let declaration): "Rechecking \(declaration.app.name) and requesting the reset"
        case .upgrade: "Preparing app updates"
        case .xcode: "Checking Xcode folders and moving to Trash"
        case .advanced: "Rechecking package caches and installer downloads before moving to Trash"
        case .docker: "Rechecking and pruning local build cache"
        }
    }
}

extension ToolRequest {
    static func review(_ review: CleanupRetry.Review, for group: CleanupRetry, smartFolders: [URL],
                       blocker: CleanupBlocker? = nil, remaining: Bool = false) -> Self {
        let action: Action
        var roots: [URL]?
        switch review {
        case .trash(let plan, let smart):
            action = .retryFiles(plan, smart: smart)
            if smart { roots = smartFolders }
        case .app(let plan): action = .manageApps(plan)
        case .restore(let files): action = .restore(files)
        case .files(let tool, let items):
            switch tool {
            case .advanced: action = .advanced(items)
            case .ai: action = .ai(items)
            case .mail: action = .mail(items)
            case .leftovers: action = .leftovers(items)
            case .browser: action = .browser(items)
            case .xcode: action = .xcode(items)
            }
        }
        return Self(action: action, retry: Retry(group: group, remaining: remaining, blocker: blocker,
                                                reviewed: review.count, smartFolders: roots))
    }

    var bulkCount: Int {
        guard retry == nil else { return 0 }
        switch action {
        case .smart(let plan): return plan.cleanup?.count ?? 0
        case .uninstall(_, let extras): return extras.count + 1
        case .manageApps(let plan) where !plan.isReset && !plan.isLeftovers: return plan.items.count
        case .browser(let items), .xcode(let items), .advanced(let items), .ai(let items),
             .mail(let items): return items.count
        default: return 0
        }
    }

    var splitRequired: Bool {
        guard case .smart(let plan) = action else { return false }
        return bulkCount > BulkCleanup.batchLimit && bulkCount < plan.count
    }

    func checkpoint() throws -> BulkCleanup? {
        guard bulkCount > 1 else { return nil }
        guard bulkCount <= BulkCleanup.capacity else { throw CocoaError(.fileWriteOutOfSpace) }
        return try BulkCleanup(groups: reviewGroups(for: nil), planned: bulkCount)
    }

    func skippedItems(in results: [ActivityRecord]) -> [CleanupRetry] {
        guard results.contains(where: { $0.fileUseFailure != nil }) else { return [] }
        return reviewGroups(for: results)
    }

    private func reviewGroups(for results: [ActivityRecord]?) -> [CleanupRetry] {
        switch action {
        case .retryFiles(let plan, let smart): return CleanupRetry.trash(plan, smart: smart, results: results)
        case .browser(let items): return CleanupRetry.files(.browser, items, results: results)
        case .xcode(let items): return CleanupRetry.files(.xcode, items, results: results)
        case .advanced(let items): return CleanupRetry.files(.advanced, items, results: results)
        case .ai(let items): return CleanupRetry.files(.ai, items, results: results)
        case .mail(let items): return CleanupRetry.files(.mail, items, results: results)
        case .leftovers(let items): return CleanupRetry.files(.leftovers, items, results: results)
        case .uninstall(let app, let extras):
            guard let plan = AppPlan([app], extras: extras) else { return [] }
            return CleanupRetry.apps(plan, results: results)
        case .manageApps(let plan): return CleanupRetry.apps(plan, results: results)
        case .restore(let files): return results.map { CleanupRetry.restore(files, results: $0) } ?? []
        case .smart(let plan):
            guard let cleanup = plan.cleanup else { return [] }
            return CleanupRetry.smart(cleanup, results: results)
        default: return []
        }
    }
}

extension ActivityRecord {
    static func startup(_ item: StartupItem, enabled: Bool, error: String?) -> Self {
        Self(enabled ? .startupOn : .startupOff, title: item.label, detail: item.url.path, failure: error)
    }

    static func cloud(_ result: CloudReceipt) -> Self {
        Self(.cloud, title: result.file.url.lastPathComponent, detail: result.file.url.path,
             bytes: result.file.allocated, failure: result.failure)
    }

    static func privacy(_ entry: PrivacyDeclaration, error: String?) -> Self {
        Self(.privacy, title: "\(entry.app.name) · \(entry.category.rawValue) privacy reset",
             detail: entry.app.bundleID, failure: error)
    }

    static func docker(reclaimed: Int64?, error: String?) -> Self {
        Self(.docker, title: "Docker build cache", bytes: reclaimed, failure: error)
    }
}

func appIsRunning(_ id: String) -> Bool {
    !NSRunningApplication.runningApplications(withBundleIdentifier: id).isEmpty
}

func appIsKnown(_ id: String) -> Bool {
    appIsRunning(id) || NSWorkspace.shared.urlForApplication(withBundleIdentifier: id) != nil
}

func xcodeIsBusy() -> Bool {
    XcodeStorage.isBusy()
}
