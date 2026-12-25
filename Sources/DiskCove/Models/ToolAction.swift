import AppKit
import CoveCore

struct ToolRequest: Identifiable, Sendable {
    let id = UUID()
    let action: Action

    enum Action: Sendable {
        case uninstall(InstalledApp, Set<URL>)
        case leftovers([ToolItem])
        case browser([ToolItem])
        case startup(StartupItem, enabled: Bool)
        case cloud([CloudFile])
        case ai([ToolItem])
        case mail([ToolItem])
        case restore(TrashRecovery)
        case privacy(PrivacyDeclaration)
        case upgrade(BrewUpdate)
        case xcode([ToolItem])
        case docker(DockerReport)
    }

    func conflicts(with ignored: IgnoreList) -> Bool {
        switch action {
        case .uninstall(let app, let extras):
            ignored.overlaps(app.url) || extras.contains(where: ignored.overlaps)
        case .leftovers(let items), .ai(let items), .browser(let items), .xcode(let items), .mail(let items):
            items.contains { ignored.overlaps($0.url) }
        case .cloud(let files): files.contains { ignored.contains($0.url) }
        case .restore(let file): ignored.overlaps(file.original) || ignored.overlaps(file.trashed)
        case .startup, .privacy, .upgrade, .docker: false
        }
    }

    var progress: String {
        switch action {
        case .uninstall(let app, _): "Checking and uninstalling \(app.name)"
        case .leftovers: "Rechecking apps and moving selected leftovers to Trash"
        case .browser: "Rechecking browsers and moving selected caches to Trash"
        case .startup: "Verifying and changing the startup setting"
        case .cloud: "Checking sync status and removing local downloads"
        case .ai: "Checking model files and moving the selection to Trash"
        case .mail: "Checking Mail downloads and moving the selection to Trash"
        case .restore: "Checking the file and its original folder"
        case .privacy(let declaration): "Rechecking \(declaration.app.name) and requesting the reset"
        case .upgrade(let update): "Verifying and updating \(update.appURL.deletingPathExtension().lastPathComponent) with Homebrew"
        case .xcode: "Checking Xcode folders and moving to Trash"
        case .docker: "Rechecking and pruning local build cache"
        }
    }
}

enum ActivityEntry: Sendable {
    case file(Receipt)
    case tool(ToolReceipt)
    case restore(TrashRecovery, error: String?)
    case startup(StartupItem, enabled: Bool, error: String?)
    case cloud(CloudReceipt)
    case privacy(PrivacyDeclaration, error: String?)
    case upgrade(BrewUpdate, error: String?)
    case docker(reclaimed: Int64?, error: String?)

    var recovery: TrashRecovery? {
        switch self {
        case .file(let receipt): receipt.recovery
        case .tool(let receipt): receipt.recovery
        default: nil
        }
    }

    var failure: String? {
        switch self {
        case .file(let receipt): receipt.failure
        case .tool(let receipt): receipt.failure
        case .cloud(let receipt): receipt.failure
        case .docker(_, let error), .upgrade(_, let error), .startup(_, _, let error), .privacy(_, let error),
             .restore(_, let error): error
        }
    }
}

func appIsRunning(_ id: String) -> Bool {
    !NSRunningApplication.runningApplications(withBundleIdentifier: id).isEmpty
}

func appIsKnown(_ id: String) -> Bool {
    appIsRunning(id) || NSWorkspace.shared.urlForApplication(withBundleIdentifier: id) != nil
}

func xcodeIsBusy() -> Bool {
    if appIsRunning("com.apple.dt.Xcode") { return true }
    let check = Process()
    check.executableURL = URL(fileURLWithPath: "/usr/bin/pgrep")
    check.arguments = ["-x", "Xcode|xcodebuild|swift-build|swift-test"]
    check.standardOutput = FileHandle.nullDevice
    do {
        try check.run()
        check.waitUntilExit()
        return check.terminationReason != .exit || check.terminationStatus != 1
    } catch { return true }
}
