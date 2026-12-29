import SwiftUI
import CoveCore
import UserNotifications

@main
@MainActor
enum TidyBeaconMain {
    static func main() {
        do {
            if CommandLine.arguments.dropFirst().first == BeaconUpdate.relaunchArgument {
                do { try BeaconUpdate.finishRelaunch(CommandLine.arguments) } catch { exit(1) }
                return
            }
            // Acquire ownership before SwiftUI constructs Workspace and reads saved activity.
            SingleInstance.diagnostic = { message in
                let defaults = UserDefaults.standard
                let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "—"
                let recent = defaults.stringArray(forKey: "launchEvents") ?? []
                let entry = "\(Date.now.formatted(date: .abbreviated, time: .standard)) · Build \(build) · \(message)"
                defaults.set([entry] + recent.prefix(17), forKey: "launchEvents")
            }
            guard let lock = try SingleInstance.claim() else { return }
            withExtendedLifetime(lock) { TidyBeaconApp.main() }
        } catch {
            SingleInstance.diagnostic("Couldn’t acquire session")
            let alert = NSAlert(error: error)
            alert.messageText = "TidyBeacon couldn’t establish a single session."
            alert.runModal()
        }
    }
}

struct TidyBeaconApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @Environment(\.openWindow) private var openWindow
    @State private var workspace = Workspace()
    @State private var metrics = Metrics()
    @AppStorage("beaconAppearance") private var appearance = BeaconAppearance.night
    @AppStorage("showMenuMonitor") private var showMenuMonitor = true

    var body: some Scene {
        WindowGroup("TidyBeacon", id: "main", for: String.self) { _ in
            ContentView(workspace: workspace, metrics: metrics)
                .environment(workspace)
                .preferredColorScheme(appearance.scheme)
                .frame(minWidth: 930, minHeight: 650)
                .onAppear { [openWindow] in
                    delegate.workspace = workspace
                    SingleInstance.dashboardReady()
                    workspace.beaconUpdates.dashboardReady()
                    delegate.health = metrics.health
                    delegate.showDashboard = { openWindow(id: "main", value: "dashboard") }
                    delegate.openPendingMonitor()
                }
                .onChange(of: workspace.locked) { if !workspace.locked { delegate.openPendingMonitor() } }
        } defaultValue: { "dashboard" }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 1120, height: 768)
        .commands {
            CommandGroup(replacing: .newItem) {}
            CommandGroup(after: .appInfo) {
                Button("Check for TidyBeacon Updates…") {
                    openWindow(id: "main", value: "dashboard")
                    NSApp.activate()
                    workspace.beaconUpdates.open()
                }.disabled(workspace.locked)
            }
            CommandMenu("Storage") {
                Button("Smart Scan") { workspace.startSmartScan() }
                    .keyboardShortcut("r", modifiers: [.command, .shift]).disabled(workspace.locked)
                Button("Scan for Clutter") { workspace.start(.cleanup) }
                    .keyboardShortcut("r").disabled(workspace.locked)
                Button("Scan Downloads") { workspace.start(.downloads) }
                    .keyboardShortcut("j").disabled(workspace.locked)
                Button("Mail Downloads") { workspace.page = .mail }.disabled(workspace.moving || workspace.reviewing)
                Button("Trash Review") { workspace.page = .trash }.disabled(workspace.moving || workspace.reviewing)
                Button("Analyze Folder…") { workspace.chooseFolder(.space) }
                    .keyboardShortcut("o").disabled(workspace.locked)
                Button("Find Duplicates…") { workspace.chooseFolder(.duplicates) }
                    .keyboardShortcut("d", modifiers: [.command, .shift]).disabled(workspace.locked)
                Button("Review Large & Old Files…") { workspace.chooseFolder(.files) }.disabled(workspace.locked)
                Button("Find Similar Images…") { workspace.chooseFolder(.similar) }.disabled(workspace.locked)
                Divider()
                Button("Ignore List") { workspace.page = .ignored }.disabled(workspace.moving || workspace.reviewing)
                Button("Open Trash") { workspace.openTrash() }.disabled(workspace.reviewing)
            }
            CommandGroup(replacing: .help) {
                Button("TidyBeacon Guide…") {
                    openWindow(id: "main", value: "dashboard")
                    workspace.showingGuide = true
                    NSApp.activate()
                }.disabled(workspace.locked)
            }
            CommandGroup(after: .windowArrangement) {
                ForEach(Array(Page.allCases.prefix(10).enumerated()), id: \.element) { index, page in
                    Button(page.rawValue) {
                        if page == .overview { workspace.showingSummary = false }
                        workspace.page = page
                    }
                        .keyboardShortcut(KeyEquivalent(Character(String((index + 1) % 10))))
                        .disabled(workspace.moving || workspace.reviewing)
                }
            }
        }

        Settings { BeaconSettings() }

        MenuBarExtra(isInserted: $showMenuMonitor) {
            MenuMonitor(workspace: workspace, metrics: metrics)
                .preferredColorScheme(appearance.scheme)
        } label: {
            MenuReading(metrics: metrics, workspace: workspace)
        }
        .menuBarExtraStyle(.window)
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, UNUserNotificationCenterDelegate {
    weak var workspace: Workspace?
    var showDashboard: (() -> Void)?
    weak var health: HealthMonitor?
    private var destination: HealthDestination?

    func applicationDidBecomeActive(_ notification: Notification) {
        Task { await workspace?.verifyHandoffs() }
    }

    func applicationWillFinishLaunching(_ notification: Notification) {
        guard Bundle.main.bundleIdentifier != nil else { return }
        UNUserNotificationCenter.current().delegate = self
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
                                            didReceive response: UNNotificationResponse) async {
        guard response.actionIdentifier == UNNotificationDefaultActionIdentifier else { return }
        let request = response.notification.request
        guard let route = HealthDestination(notification: request.identifier,
                                            incident: request.content.userInfo["incident"] as? String) else { return }
        await MainActor.run {
            self.destination = route
            self.showDashboard?()
            self.openPendingMonitor()
            NSApp.unhide(nil)
            NSApp.activate()
        }
    }

    func openPendingMonitor() {
        guard let workspace, let destination, !workspace.locked else { return }
        self.destination = nil
        switch destination {
        case .inbox:
            workspace.monitorTab = .inbox
            workspace.page = .monitor
        case .updates: workspace.page = .updates
        case .malware: workspace.page = .malware
        case .integrity: workspace.page = .integrity
        case .startup: workspace.maintenance.reviewStartup(workspace)
        case .app(let id):
            health?.requestedIncident = id
            workspace.monitorTab = .apps
            workspace.page = .monitor
        case .recovery:
            workspace.page = .activity
            workspace.showingRecovery = true
        case .devices:
            workspace.monitorTab = .devices
            workspace.page = .monitor
        case .storage, .health:
            workspace.monitorTab = destination == .storage ? .storage : .health
            workspace.page = .monitor
        }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let workspace else { return .terminateNow }
        if workspace.moving || workspace.beaconUpdates.installing || workspace.maintenance.protection.refreshing {
            SingleInstance.declineHandoff()
            workspace.error = "An operation is still running. Quit again once it finishes."
            return .terminateCancel
        }
        workspace.cancel()
        workspace.maintenance.interrupt()
        // Allow the scanner to reap its child and remove its private file list before quitting.
        guard MalwareScanner.running else { return .terminateNow }
        Task {
            while MalwareScanner.running { try? await Task.sleep(for: .milliseconds(50)) }
            NSApp.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationDidFinishLaunching(_ notification: Notification) {
        DistributedNotificationCenter.default().addObserver(
            self, selector: #selector(showMain), name: SingleInstance.reopen, object: String(getpid())
        )
        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(checkLaunch), name: NSWorkspace.didLaunchApplicationNotification, object: nil
        )
        NSApp.setActivationPolicy(.regular)
        NSApp.activate()
    }

    @objc private func showMain(_ notification: Notification) {
        showDashboard?()
        NSApp.unhide(nil)
        NSApp.activate()
    }

    // Older releases can be launched after this one and do not check the lock.
    @objc private func checkLaunch(_ notification: Notification) {
        guard workspace?.beaconUpdates.installing != true,
              let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
              SingleInstance.isOlder(app) == true else { return }
        _ = app.terminate()
        showMain(notification)
    }
}
