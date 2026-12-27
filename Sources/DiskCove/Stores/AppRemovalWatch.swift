import SwiftUI
import CoveCore

@MainActor @Observable
final class AppRemovalWatch {
    private weak var workspace: Workspace?
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var inventory = AppWatchInventory()
    private(set) var pending = [AppRemoval]()
    private(set) var problem: String?
    var enabled = UserDefaults.standard.bool(forKey: "watchAppRemoval") {
        didSet {
            UserDefaults.standard.set(enabled, forKey: "watchAppRemoval")
            pending.removeAll()
            problem = nil
            pause()
        }
    }

    func start(workspace: Workspace) {
        self.workspace = workspace
        if task == nil { pause() }
    }

    func dismiss(_ removal: AppRemoval) { pending.removeAll { $0.id == removal.id } }

    func pause() {
        task?.cancel()
        task = nil
        inventory = AppWatchInventory()
        guard enabled else { return }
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
        let job = Task.detached(priority: .background) { [inventory, pending] in
            var next = inventory
            let remaining = pending.filter {
                !ignored.overlaps($0.url) && !ignored.overlaps($0.app.url) && $0.isCurrent(in: apps)
            }
            let removed = try next.poll(apps, ignoring: ignored)
            return (next, remaining, removed)
        }
        let result = await withTaskCancellationHandler { await job.result } onCancel: { job.cancel() }
        guard !Task.isCancelled, workspace?.ignored == ignored else { return }
        do {
            let (next, remaining, removed) = try result.get()
            inventory = next
            let live = remaining.filter { match in pending.contains { $0 === match } }
            let updated = live + removed
            if updated.map(\.id) != pending.map(\.id) { pending = updated }
            problem = nil
        } catch {
            pending.removeAll()
            problem = "Couldn’t verify removals. Check Applications and Trash access."
        }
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
