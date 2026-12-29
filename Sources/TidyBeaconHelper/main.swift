import CoveCore
import Foundation
import ServiceManagement
import UserNotifications

// launchd schedules one pass. This executable cannot register or enable itself.
guard Array(CommandLine.arguments.dropFirst()) == ["--background-check"] else { exit(64) }
do {
    let worker = BackgroundProtection()
    let start = Date()
    let approved: @Sendable () -> Bool = {
        let app = Bundle.main.bundleURL
        return app.pathExtension == "app" && Bundle.main.bundleIdentifier == "org.diskcove.app" &&
            Bundle.main.executableURL?.path == app.appending(path: "Contents/MacOS/TidyBeaconHelper").path &&
            HelperRegistration.bundled(in: app) &&
            SMAppService.agent(plistName: HelperRegistration.label + ".plist").status == .enabled
    }
    try await worker.run(approved: approved)
    try await worker.deliverAlerts(since: start, preferences: {
        UserDefaults.standard.persistentDomain(forName: "org.diskcove.app") ?? [:]
    }, authorized: {
        guard approved() else { return false }
        let settings = await UNUserNotificationCenter.current().notificationSettings()
        return settings.authorizationStatus == .authorized && settings.alertSetting == .enabled
    }, send: {
        let content = UNMutableNotificationContent()
        content.title = "TidyBeacon needs your attention"
        content.body = "Review the latest background checks in the Alert Inbox."
        let request = UNNotificationRequest(identifier: "diskcove.inbox", content: content, trigger: nil)
        try await UNUserNotificationCenter.current().add(request)
    })
} catch is CancellationError {
    // The GUI took ownership, the user paused checks or the time budget expired.
} catch {
    exit(1)
}
