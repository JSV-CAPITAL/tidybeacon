import CoreServices
import Foundation

/// Advisory only. The original scan and move-time checks still decide eligibility.
public struct ItemInsight: Sendable {
    public enum Advice: String, Sendable {
        case keep = "Keep"
        case review = "Review first"
        case remove = "Consider removing"
    }

    public enum Confidence: String, Sendable {
        case high = "High"
        case moderate = "Moderate"
        case limited = "Limited"
    }

    public enum Recovery: String, Sendable {
        case receipt = "Put Back requires a verified receipt and an unchanged item in Trash. Check Recovery Center before emptying Trash."
        case finder = "No TidyBeacon undo for this move. Check Trash in Finder before emptying it."
        case protected = "TidyBeacon keeps this item in place."
    }

    public let confidence: Confidence
    public let advice: Advice
    public let source: String
    public let detail: String
    public let recovery: Recovery
    public let bundleHint: String?
    private let document: FileItem?

    fileprivate init(_ advice: Advice, _ source: String, _ detail: String, _ recovery: Recovery,
                     bundle: String? = nil, document: FileItem? = nil, confidence: Confidence = .moderate) {
        self.confidence = advice == .keep ? .limited : confidence
        self.advice = advice
        self.source = source
        self.detail = detail
        self.recovery = recovery
        bundleHint = bundle
        self.document = document
    }

    // Only the creating application label, never authors, contents or download URLs.
    public func creatorLabel() async -> String? {
        guard let document, document.isCurrent(), !Task.isCancelled,
              let item = MDItemCreateWithURL(nil, document.url as CFURL),
              let raw = MDItemCopyAttribute(item, kMDItemCreator) as? String,
              document.isCurrent() else { return nil }
        return Downloads.Source.appLabel(raw)
    }

    static func file(_ file: FileItem, kind: Kind?, home: URL) -> Self {
        guard file.isCurrent() else {
            return Self(.keep, "Item unavailable", "This file changed or can’t be verified. Scan again.", .protected)
        }
        if let kind, kind == .caches || kind == .logs {
            let root = home.appending(path: kind.path).pathComponents
            let parts = file.url.pathComponents
            guard parts.starts(with: root), kind.accepts(file, at: .now) else {
                return Self(.keep, "Unconfirmed location or age", "Check the file in Finder and scan again.", .protected)
            }
            let folder = parts.dropFirst(root.count).dropLast().first
            let hint = folder.flatMap { $0.wholeMatch(of: /[a-zA-Z0-9-]+(\.[a-zA-Z0-9-]+)+/) == nil ? nil : $0 }
            let source = folder.map { "\(kind.rawValue) · folder named \($0)" } ?? kind.rawValue
            if kind == .logs {
                return Self(.review, source, "This diagnostic record is at least 30 days old. Removing it loses that event’s history. Keep it if you’re investigating an issue.", .receipt, bundle: hint)
            }
            return Self(.remove, source, "This file in the cache folder is at least 30 days old. Apps usually rebuild caches, so the next launch may be slower or require a download. Quit the app first.", .receipt, bundle: hint)
        }
        if kind == .copies {
            return Self(.review, "Exact content match", "Another file had identical bytes during the scan. Differences or uncertainty in extended attributes protect the whole group. Keep the copy in the location your apps use.", .receipt, document: file, confidence: .high)
        }
        let category = Downloads.category(of: file)
        var source = category == .other ? "Personal file" : "\(category.rawValue) · by extension"
        if file.url.pathComponents.starts(with: home.appending(path: "Downloads").pathComponents) {
            var buffer = [UInt8](repeating: 0, count: 512)
            if case .app(let name) = Downloads.source(of: file, buffer: &buffer) {
                source = "Download label · \(name) (unverified)"
            }
        }
        switch category {
        case .installers:
            return Self(.review, source, "The extension suggests an installer or disk image. It may contain other files. Eject it first and keep it if you need an offline copy.", .receipt)
        case .archives:
            return Self(.keep, source, "The extension suggests an archive. Verify that you have the contents elsewhere before moving this possible backup.", .receipt)
        default:
            return Self(.keep, source, "This may be your only copy. Size and age alone don’t establish that a file is unused. Preview it first. Moving a synced file can affect other devices.", .receipt, document: file)
        }
    }

    public enum Tool: Sendable {
        case browser, xcode, mail, model, assistant, leftover
    }

    public static func tool(_ item: ToolItem, in tool: Tool) -> Self {
        let folder: Recovery = item.recoveryTree == nil ? .finder : .receipt
        switch tool {
        case .browser:
            return Self(.review, item.label, "This browser profile stores reusable site resources here. Quit the browser first. Pages may load more slowly while the cache refills.", folder)
        case .xcode:
            let logs = item.url.lastPathComponent == "Logs"
            return Self(.review, "Xcode · \(item.label)", logs
                ? "Build logs can help diagnose project failures. Xcode can’t recreate past logs. Finish builds and quit Xcode first."
                : "Xcode uses this generated data to speed up development. Finish builds and quit Xcode. Your next build or indexing pass may take longer.", folder)
        case .mail:
            return Self(.keep, "Apple Mail attachment", "This is a local attachment copy. Mail may still have the original message, but edits here could be unique. Save your work and quit Mail first.", .receipt)
        case .model:
            return Self(.keep, item.label, "This model folder may include multiple revisions or unique weights. Moving it takes the model offline. Back up any custom files first.", .finder)
        case .assistant:
            return Self(.review, item.label, "This assistant cache has been inactive for at least 30 days. Close the assistant first. It may need to rebuild or download resources.", .finder)
        case .leftover:
            return Self(.review, item.label, "Multiple old locations match the same app identifier. Another copy may still use these settings, logs or caches. Removing them can reset preferences or lose diagnostic history.", .finder)
        }
    }

    public static func related(_ item: ToolItem, app: InstalledApp, protected: Bool) -> Self {
        let source = "\(app.name) · \(app.bundleID)"
        if protected {
            let reason: String
            if app.sharedData {
                reason = "Another copy may use these files, or ownership couldn’t be verified."
            } else if let blocked = app.blocked {
                reason = blocked
            } else if item.label == "Sandbox container" {
                reason = app.recoveryOwner?.sandboxed == true
                    ? "Only recognized caches with private ownership and accessible Trash qualify. The container, documents and settings stay in place."
                    : "No matching signed sandbox entitlement and recoverable installation could be verified."
            } else if item.label.hasSuffix("Application Support") {
                reason = "This folder may contain projects or accounts. Named caches require a signed owner, a recognized layout and recovery access."
            } else if ["Cache", "Logs", "Preferences"].contains(item.label) {
                reason = "The location may contain sensitive files, links or data with uncertain ownership or access."
            } else {
                reason = "This location can contain private data or saved sessions."
            }
            return Self(.keep, source, reason, .protected)
        }
        let detail = switch item.label {
        case "Preferences": "These settings match the app’s bundle ID. Removing them may reset the app to defaults."
        case "Logs": "These diagnostics match the app’s bundle ID. Removing them loses the history of past issues."
        default: "This cache matches the app’s bundle ID or a recognized generated cache layout. The app may need to fetch or regenerate data the next time it runs."
        }
        return Self(.review, source, detail, app.recoveryPaths.contains(item.url) ? .receipt : .finder)
    }

    public static func advanced(_ kind: AdvancedStorage.Kind, selection: ToolItem?) -> Self {
        guard let selection else { return Self(.keep, kind.rawValue, kind.guidance, .protected) }
        let brewFragment = kind == .partial && selection.url.pathExtension == "incomplete"
        let receipt = [.diagnostics, .homebrew, .installer].contains(kind) || brewFragment
            || (kind == .app && selection.recoveryTree != nil)
        return Self(.review, kind == .app ? selection.label : kind.rawValue, kind.guidance,
                    receipt ? .receipt : .finder, confidence: kind.confidence)
    }
}

public extension Report {
    func insight(for file: FileItem, kind: Kind? = nil) -> ItemInsight {
        .file(file, kind: kind, home: home)
    }
}

public extension SmartCleanup.Entry {
    var ruleKind: AdvancedStorage.Kind? { advancedKind }
}

public extension SmartCleanup.Section {
    func insight(for item: SmartCleanup.Entry) -> ItemInsight {
        if let kind = item.advancedKind { return .advanced(kind, selection: item.tool) }
        if let tool = item.tool {
            switch id {
            case .browser: return .tool(tool, in: .browser)
            case .xcode: return .tool(tool, in: .xcode)
            case .mail: return .tool(tool, in: .mail)
            default: break
            }
        }
        if let file = item.previewFile {
            let kind: Kind? = switch id {
            case .logs: .logs
            case .caches: .caches
            case .copies, .personalCopies: .copies
            default: nil
            }
            return .file(file, kind: kind, home: home)
        }
        return .init(.keep, "Unknown item", "Check this item in Finder and scan again.", .protected)
    }
}

public extension AdvancedStorage.Kind {
    var confidence: ItemInsight.Confidence {
        switch self {
        case .app, .npm, .go, .pnpm, .pip, .cargo, .gradle, .npmLog, .homebrew, .yarn: .high
        case .partial, .diagnostics, .installer: .moderate
        default: .limited
        }
    }

    var guidance: String {
        switch self {
        case .homebrew: "Cached package downloads. A later install or reinstall may need internet access."
        case .npmLog: "Dated npm debug logs. Keep them if you need to investigate a failed package installation."
        case .npm: "npm rebuilds this download cache. Offline installs can fail until it refills."
        case .yarn: "Global package downloads. Yarn may need to fetch dependencies again."
        case .pnpm: "Registry metadata only. Later package lookups may need internet access."
        case .pip: "pip rebuilds these cached responses. The next install may download packages again."
        case .go: "Generated cache entries only. Finish Go builds first. The next build may be slower."
        case .gradle: "Local build outputs. Finish Gradle tasks first. The next build may need to run more tasks."
        case .cargo: "Downloaded crates from the default registry. Offline builds may need the cached packages."
        case .partial: "Gradle, Rustup or Homebrew download fragments. Finish installs first. An interrupted transfer may need to restart."
        case .diagnostics: "Older crash, resource and hang reports. Keep reports you need for troubleshooting."
        case .app: "A known app folder with a recognized cache index and generated entries. Quit the app first. It may load more slowly next time."
        case .preference: "macOS couldn’t parse this older settings file. The app may use its own format. Keep it and check the app’s settings."
        case .unregistered: "macOS couldn’t locate the app for these older preferences. An offline or unregistered copy may still need them. Review in Finder."
        case .installer: "Partial downloads may still be resumable. Moving one can force a fresh download."
        case .store: "Projects can share these files. Use pnpm’s store management tools to prune unused packages."
        case .backup: "Dates come from backup metadata when available. A backup may be the only copy. Use Manage Backups in Finder."
        case .archive: "Keep releases and debug symbols for crash reports. Review builds in Xcode’s Organizer."
        case .support: "Xcode may need these files to debug a connected device. Check the device version in Finder first."
        case .simulator: "These devices are unavailable to the selected Xcode. Reinstall the runtime or review them in Devices and Simulators."
        case .inactive: "Last boot dates come from Xcode. These stopped devices can contain unique test data. Review in Devices and Simulators."
        case .runtime: "A newer runtime for this platform is installed. Review older test targets and disk usage in Xcode Settings."
        }
    }
}
