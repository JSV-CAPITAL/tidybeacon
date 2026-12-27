import Combine
import CoveCore
import SwiftUI

@MainActor @Observable
final class DeviceMonitor {
    private let defaults: UserDefaults
    @ObservationIgnored private weak var health: HealthMonitor?
    @ObservationIgnored private var events: AnyCancellable?
    @ObservationIgnored private var pending = false
    @ObservationIgnored private var spaceSince: Date?
    @ObservationIgnored private var batterySince: Date?
    private(set) var updated: Date?
    private(set) var refreshing = false
    private(set) var drives: [ConnectedDrive]?
    private(set) var accessories: [ConnectedAccessory]?
    private(set) var ejecting: ConnectedDrive?
    private(set) var message: String?
    private(set) var problem: String?

    var warnForSpace: Bool {
        didSet { defaults.set(warnForSpace, forKey: "externalSpaceAlerts"); checkAlerts() }
    }
    var warnForBattery: Bool {
        didSet { defaults.set(warnForBattery, forKey: "accessoryBatteryAlerts"); checkAlerts() }
    }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        warnForSpace = defaults.bool(forKey: "externalSpaceAlerts")
        warnForBattery = defaults.bool(forKey: "accessoryBatteryAlerts")
    }

    func start(health: HealthMonitor) {
        guard self.health == nil else { return }
        self.health = health
        let center = NSWorkspace.shared.notificationCenter
        let signals = [NSWorkspace.didMountNotification, NSWorkspace.didUnmountNotification,
                       NSWorkspace.didRenameVolumeNotification, NSWorkspace.didWakeNotification]
        events = Publishers.MergeMany(signals.map { center.publisher(for: $0) }).sink { [weak self] event in
            let mounted = event.name == NSWorkspace.didMountNotification
            Task { @MainActor in
                if mounted { self?.message = nil }
                self?.refresh()
            }
        }
        Task { [weak self] in
            while self != nil && !Task.isCancelled {
                self?.refresh()
                try? await Task.sleep(for: .seconds(30))
            }
        }
    }

    func refresh() {
        guard !refreshing else { pending = true; return }
        refreshing = true
        Task {
            let snapshot = await Task.detached(priority: .utility) {
                (ConnectedDrive.mounted(), ConnectedAccessory.connected())
            }.value
            refreshing = false
            if pending {
                pending = false
                refresh()
                return
            }
            (drives, accessories) = snapshot
            updated = .now
            checkAlerts()
        }
    }

    private func checkAlerts() {
        let space = warnForSpace && drives?.contains(where: \.lowSpace) == true
        let battery = warnForBattery && accessories?.contains(where: \.lowBattery) == true
        spaceSince = space ? spaceSince ?? .now : nil
        batterySince = battery ? batterySince ?? .now : nil
        if let spaceSince {
            health?.notify("deviceSpace", title: "External drive running low",
                           body: "Open Devices to explore the drive or review its Trash.", since: spaceSince)
        }
        if let batterySince {
            health?.notify("deviceBattery", title: "Accessory battery low",
                           body: "Open Devices to see which accessory needs charging.", since: batterySince)
        }
    }

    func dismissResult() {
        problem = nil
        message = nil
    }

    func eject(_ drive: ConnectedDrive) {
        guard ejecting == nil else { return }
        ejecting = drive
        dismissResult()
        Task {
            do {
                try await drive.eject()
                message = "macOS unmounted \(drive.name). Check Finder before disconnecting the disk."
            } catch {
                problem = error.localizedDescription
            }
            ejecting = nil
            refresh()
        }
    }
}
