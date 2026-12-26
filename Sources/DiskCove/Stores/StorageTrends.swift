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
    private var liveDrop: Int64 = 0
    private(set) var warning: String?
    private(set) var measuring = false
    private(set) var clearing = false
    @ObservationIgnored private var measurement: Task<Void, Never>?
    @ObservationIgnored private var pending: Task<Void, Never>?
    @ObservationIgnored private var lastAttempt: Date?
    var limitGB: Int {
        didSet { defaults.set(limitGB, forKey: "dropLimitGB") }
    }

    var alert: String? {
        guard recording, let current else { return nil }
        let drop = max(liveDrop, history.drop(to: current))
        return drop >= Int64(limitGB) * 1_000_000_000 ? "Free space fell by \(bytes(drop)) in the last 24 hours" : nil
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
        let previous = alert
        current = StorageTrend.Point(available: available, total: total)
        if let current { liveDrop = livePeak.observe(current) }
        update()
        let elapsed = Date().timeIntervalSince(lastAttempt ?? .distantPast)
        if elapsed >= 6 * 3600 || (elapsed >= 900 && previous == nil && alert != nil) {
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
            liveDrop = 0
        }
    }

    func setWatching(_ folder: TrackedFolder, enabled: Bool) {
        stopMeasuring()
        if enabled { watching.insert(folder) } else { watching.remove(folder) }
        unavailable.remove(folder)
        defaults.set(watching.map(\.rawValue), forKey: "storageFolders")
        update()
        if enabled { measureFolders() }
    }

    func measureFolders() {
        guard recording, !clearing, !measuring, !watching.isEmpty else { return }
        lastAttempt = .now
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
                return
            }
            unavailable = watching.subtracting(result.map(\.folder))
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
                warning = "Couldn’t clear storage history. Recording is paused. Check access or reopen DiskCove and try again."
            }
        }
    }
}
