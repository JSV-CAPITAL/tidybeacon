import SwiftUI
import CoveCore

@MainActor @Observable
final class AppRemovalWatch {
    private static let savedKey = "finderRemovalInventory"
    private static let rememberKey = "rememberFinderRemovals"
    private weak var workspace: Workspace?
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var inventory = AppWatchInventory()
    @ObservationIgnored private var lastSaved: Data?
    private(set) var pending = [AppRemoval]()
    private(set) var problem: String?
    private(set) var storageProblem: String?
    private(set) var snoozed = 0
    private(set) var remember = UserDefaults.standard.bool(forKey: AppRemovalWatch.rememberKey)
    var enabled = UserDefaults.standard.bool(forKey: "watchAppRemoval") {
        didSet {
            UserDefaults.standard.set(enabled, forKey: "watchAppRemoval")
            if enabled { pause() } else { clear() }
        }
    }

    func start(workspace: Workspace) {
        self.workspace = workspace
        guard task == nil, enabled else { return }
        if remember {
            let defaults = UserDefaults.standard
            if defaults.object(forKey: Self.savedKey) != nil {
                guard let data = defaults.data(forKey: Self.savedKey),
                      let restored = try? AppWatchInventory(saved: data, apps: workspace.applications)
                else { storageProblem = "Saved reviews are unreadable. Clear them before restarting."; return }
                inventory = restored
                lastSaved = data
            }
        }
        pause()
    }

    func clear() {
        task?.cancel()
        inventory = AppWatchInventory()
        pending = []
        snoozed = 0
        problem = nil
        remember = false
        let defaults = UserDefaults.standard
        defaults.removeObject(forKey: Self.rememberKey)
        defaults.removeObject(forKey: Self.savedKey)
        lastSaved = nil
        storageProblem = defaults.object(forKey: Self.savedKey) == nil && !defaults.bool(forKey: Self.rememberKey)
            ? nil : "Couldn’t clear saved reviews. Check local preferences and try again."
        pause()
    }

    func startSaving() {
        guard enabled, !remember, storageProblem == nil else { return }
        UserDefaults.standard.set(true, forKey: Self.rememberKey)
        remember = true
        pause()
    }

    func dismiss(_ removal: AppRemoval) {
        inventory.dismiss(removal)
        pending.removeAll { $0.id == removal.id }
        changed()
    }

    func snooze(_ removal: AppRemoval) {
        inventory.snooze(removal)
        pending.removeAll { $0.id == removal.id }
        changed()
    }

    func resumeSnoozed() {
        inventory.resumeSnoozed()
        changed()
    }

    func forgetInstallations(_ apps: [InstalledApp]) {
        guard enabled else { return }
        inventory.forgetInstallations(apps)
        changed()
    }

    private func changed() {
        snoozed = inventory.snoozedCount
        if remember { save(try? inventory.saved()) }
        pause()
    }

    private func save(_ data: Data?) {
        guard storageProblem == nil else { return }
        let defaults = UserDefaults.standard
        if let data, defaults.bool(forKey: Self.rememberKey), defaults.data(forKey: Self.savedKey) == lastSaved {
            if data == lastSaved { return }
            defaults.set(data, forKey: Self.savedKey)
            if data == defaults.data(forKey: Self.savedKey) {
                lastSaved = data
                return
            }
        }
        pending = []
        storageProblem = "Saved reviews changed or couldn’t be saved. Clear them before restarting."
        task?.cancel()
    }

    func pause() {
        task?.cancel()
        task = nil
        inventory.refresh()
        guard enabled, storageProblem == nil else { return }
        task = Task { [weak self] in
            while !Task.isCancelled {
                guard let self, let workspace else { return }
                if !workspace.moving {
                    await check(workspace.applications, ignoring: workspace.ignored)
                }
                try? await Task.sleep(for: .seconds(20))
            }
        }
    }

    private func check(_ apps: Applications, ignoring ignored: IgnoreList) async {
        let job = Task.detached(priority: .background) { [inventory, remember] in
            var next = inventory
            let complete = (try? next.poll(apps, ignoring: ignored)) != nil
            return (next, complete, remember ? (try? next.saved()) : nil)
        }
        let (next, complete, data) = await withTaskCancellationHandler { await job.value } onCancel: { job.cancel() }
        guard !Task.isCancelled, workspace?.ignored == ignored, enabled else { return }
        inventory = next
        if remember { save(data) }
        guard storageProblem == nil else { return }
        snoozed = inventory.snoozedCount
        guard complete else {
            pending = []
            problem = "Couldn’t verify removals. Check Applications and Trash access. TidyBeacon will retry."
            return
        }
        if pending.map(\.id) != next.pending.map(\.id) || pending.map(\.url) != next.pending.map(\.url) {
            pending = next.pending
        }
        problem = next.limited ? "Coverage limited to 512 eligible apps and 64 reviews." :
            (next.skipped > 0 ? "Skipped \(next.skipped) unsupported app entries. Some data may be protected." : nil)
    }
}

struct RemovalBanner: View {
    let workspace: Workspace

    var body: some View {
        if let removal = workspace.removals.pending.first, workspace.page != .leftovers,
           !workspace.ignored.overlaps(removal.url), !workspace.ignored.overlaps(removal.app.url) {
            HStack {
                Label("\(removal.app.name) moved to Trash", systemImage: "trash")
                    .font(.headline).lineLimit(1).truncationMode(.middle)
                Spacer()
                Button("Review Leftovers") { workspace.page = .leftovers }
                Button("Snooze 24h") { workspace.removals.snooze(removal) }
                Button("Dismiss") { workspace.removals.dismiss(removal) }
            }.padding(12).panel(12).padding(.bottom, 10)
        }
    }
}

struct WatchToggle: View {
    @Bindable var watch: AppRemovalWatch
    var body: some View {
        Toggle("Watch for apps moved to Trash", isOn: $watch.enabled)
            .toggleStyle(.switch).controlSize(.small)
            .help("While TidyBeacon runs, compare installed apps with your Trash. Requires Trash access. No automatic removal.")
    }
}
