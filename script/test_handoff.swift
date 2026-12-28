import AppKit
import CoveCore
import SwiftUI

private struct Dashboard: App {
    @NSApplicationDelegateAdaptor(Startup.self) private var startup

    final class Startup: NSObject, NSApplicationDelegate {
        func applicationDidFinishLaunching(_ notification: Notification) {
            for window in NSApp.windows { window.setFrameAutosaveName("") }
            SingleInstance.diagnostic("AppKit launched with \(NSApp.windows.count) windows")
        }
    }

    var body: some Scene {
        WindowGroup("Handoff", id: "main") {
            Text("Handoff test").onAppear {
                SingleInstance.diagnostic("Dashboard appeared")
                HandoffFixture.ready()
            }
        }
        .defaultSize(width: 200, height: 60)
        .restorationBehavior(.disabled)
    }
}

/// The old peer can defer or refuse quit. The incoming peer enters SwiftUI after claim.
@main @MainActor
final class HandoffFixture: NSObject, NSApplicationDelegate {
    static func main() throws {
        let env = ProcessInfo.processInfo.environment
        guard let id = env["FIXTURE_ID"], id.hasPrefix("org.tidybeacon.fixture."),
              Bundle.main.bundleIdentifier == id,
              FileManager.default.homeDirectoryForCurrentUser.path == env["HOME"] else { exit(2) }
        alarm(180)
        SingleInstance.diagnostic = { signal("stage \($0)") }
        guard let session = try SingleInstance.claim() else { return }
        if env["PEER"] == "first" || env["PEER"] == "second" {
            withExtendedLifetime(session) { Dashboard.main() }
            return
        }
        let delegate = HandoffFixture()
        let app = NSApplication.shared
        app.delegate = delegate
        withExtendedLifetime((delegate, session)) { app.run() }
    }

    private static func signal(_ event: String) {
        FileHandle.standardOutput.write(Data("\(event)\n".utf8))
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        Self.ready()
    }

    static func ready() {
        Task {
            while !NSRunningApplication.current.isFinishedLaunching {
                try? await Task.sleep(for: .milliseconds(50))
            }
            SingleInstance.dashboardReady()
            Self.signal("ready")
        }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        switch ProcessInfo.processInfo.environment["PEER"] {
        case "busy":
            Self.signal("refused")
            SingleInstance.declineHandoff()
            return .terminateCancel
        case "legacy":
            Self.signal("delayed")
            DispatchQueue.main.asyncAfter(deadline: .now() + 33) {
                NSApplication.shared.reply(toApplicationShouldTerminate: true)
            }
            return .terminateLater
        case "slow":
            Self.signal("delayed")
            // One background worker on synthetic data for six seconds, beyond the previous deadline.
            DispatchQueue.global(qos: .utility).async {
                let data = Data("<plist><dict><key>build</key><integer>40</integer></dict></plist>".utf8)
                let end = ContinuousClock.now + .seconds(6)
                repeat {
                    _ = try? PropertyListSerialization.propertyList(from: data, format: nil)
                } while ContinuousClock.now < end
                DispatchQueue.main.async {
                    NSApplication.shared.reply(toApplicationShouldTerminate: true)
                }
            }
            return .terminateLater
        default:
            Self.signal("unexpected quit")
            return .terminateCancel
        }
    }
}
