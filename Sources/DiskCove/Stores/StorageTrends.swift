import CoveCore
import SwiftUI

@MainActor @Observable
final class StorageTrends {
    static let limits = [1, 5, 10, 20, 50, 100]
    let home: URL
    private let store: StorageTrendStore
    private let defaults: UserDefaults
    private(set) var recording: Bool
    private(set) var watching: Set<TrackedFolder>
    private(set) var unavailable = Set<TrackedFolder>()
    private(set) var history = StorageTrend()
    private(set) var current: StorageTrend.Point?
    @ObservationIgnored private var livePeak = StorageTrend.LivePeak()
    private(set) var growth: StorageTrend.Growth?
    private(set) var warning: String?
    private(set) var measuring = false
    private(set) var clearing = false
    @ObservationIgnored private var measurement: Task<Void, Never>?
    @ObservationIgnored private var pending: Task<Void, Never>?
    @ObservationIgnored private var lastAttempt: Date?
    @ObservationIgnored private var checkedDrop = false
    var limitGB: Int {
        didSet {
            defaults.set(limitGB, forKey: "dropLimitGB")
            refreshGrowth()
        }
    }

    var alert: String? {
        guard let growth else { return nil }
        if growth.drop > 0 { return "Free space fell by \(bytes(growth.drop)) in the last 24 hours" }
        return growth.increases.first.map { "\($0.folder.name) grew by \(bytes($0.bytes)) in the last 24 hours" }
    }

    private func refreshGrowth() {
        growth = current.flatMap { point in
            history.growth(to: point, live: livePeak.highest, threshold: Int64(limitGB) * 1_000_000_000,
                           tracking: watching.subtracting(unavailable))
        }
    }

    init(home: URL = FileManager.default.homeDirectoryForCurrentUser, defaults: UserDefaults = .standard) {
        self.home = home
        self.defaults = defaults
        store = StorageTrendStore(home: home)
        let saved = defaults.integer(forKey: "dropLimitGB")
        limitGB = Self.limits.contains(saved) ? saved : 10
        recording = !defaults.bool(forKey: "storageHistoryPaused")
        watching = Set((defaults.stringArray(forKey: "storageFolders") ?? []).compactMap(TrackedFolder.init(rawValue:)))
        update()
    }

    func observe(available: Int64?, total: Int64?) {
        guard recording, !clearing else { return }
        current = StorageTrend.Point(available: available, total: total)
        if let current { livePeak.observe(current) }
        refreshGrowth()
        update()
        let elapsed = Date().timeIntervalSince(lastAttempt ?? .distantPast)
        if (growth?.drop ?? 0) == 0 { checkedDrop = false }
        if elapsed >= 6 * 3600 || (elapsed >= 900 && !checkedDrop && (growth?.drop ?? 0) > 0) {
            measureFolders()
        }
    }

    func setRecording(_ enabled: Bool) {
        recording = enabled
        defaults.set(!enabled, forKey: "storageHistoryPaused")
        if !enabled {
            stopMeasuring()
            current = nil
            livePeak = .init()
            growth = nil
        }
    }

    func setWatching(_ folder: TrackedFolder, enabled: Bool) {
        stopMeasuring()
        if enabled { watching.insert(folder) } else { watching.remove(folder) }
        unavailable.remove(folder)
        refreshGrowth()
        defaults.set(watching.map(\.rawValue), forKey: "storageFolders")
        update()
        if enabled { measureFolders() }
    }

    func measureFolders() {
        guard recording, !clearing, !measuring, !watching.isEmpty else { return }
        lastAttempt = .now
        checkedDrop = (growth?.drop ?? 0) > 0
        measuring = true
        let rules = IgnoreList(defaults: defaults)
        let job = Task.detached(priority: .utility) { [home, watching] in
            try TrackedFolder.allCases.filter(watching.contains).compactMap { folder in
                try Task.checkCancellation()
                return try folder.measure(home: home, ignoring: rules)
            }
        }
        measurement = Task {
            let result = await withTaskCancellationHandler {
                try? await job.value
            } onCancel: { job.cancel() }
            guard !Task.isCancelled else { return }
            measuring = false
            guard let result, rules == IgnoreList(defaults: defaults) else {
                unavailable = watching
                refreshGrowth()
                return
            }
            unavailable = watching.subtracting(result.map(\.folder))
            if let reading = Disk()?.reading {
                current = reading
                livePeak.observe(reading)
            }
            update(result)
        }
    }

    private func stopMeasuring() {
        measurement?.cancel()
        measuring = false
        lastAttempt = nil
    }

    // Serialize preference changes, completed measurements and clearing in the order requested.
    private func update(_ measured: [StorageTrend.Measurement] = []) {
        pending = Task { [pending, current, watching] in
            await pending?.value
            do {
                history = try await store.update(point: current, watching: watching, measured: measured)
                warning = nil
            } catch {
                warning = "Couldn’t read or save storage history. Check Application Support access or clear the saved history."
            }
            refreshGrowth()
        }
    }

    func clear() {
        guard !clearing else { return }
        clearing = true
        setRecording(false)
        pending = Task { [pending] in
            await pending?.value
            defer { clearing = false }
            do {
                try await store.clear()
                history = StorageTrend()
                watching = []
                unavailable = []
                defaults.removeObject(forKey: "storageFolders")
                warning = nil
            } catch {
                warning = "Couldn’t clear storage history. Recording is paused. Check access or reopen TidyBeacon and try again."
            }
        }
    }
}
