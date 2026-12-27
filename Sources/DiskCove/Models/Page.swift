import SwiftUI
import CoveCore

enum Page: String, Identifiable, CaseIterable {
    case overview = "Overview"
    case cleanup = "Quick Cleanup"
    case space = "Space Explorer"
    case duplicates = "Duplicates"
    case monitor = "System Monitor"
    case activity = "Activity"
    case uninstaller = "App Manager"
    case developer = "Developer"
    case files = "Large & Old"
    case similar = "Similar Images"
    case leftovers = "Leftovers"
    case updates = "App Updates"
    case browser = "Browser Privacy"
    case startup = "Startup Items"
    case cloud = "Cloud Cleanup"
    case ai = "AI Storage"
    case malware = "Malware Scan"
    case integrity = "App Integrity"
    case privacy = "App Privacy"
    case downloads = "Downloads"
    case ignored = "Ignore List"
    case mail = "Mail Downloads"
    case trash = "Trash Review"
    case assistant = "Assistant"
    case advanced = "Advanced Cleanup"

    var id: Self { self }
    var icon: String {
        switch self {
        case .overview: "square.grid.2x2.fill"
        case .assistant: "list.bullet.clipboard"
        case .advanced: "shippingbox.fill"
        case .cleanup: "sparkles"
        case .files: "doc.badge.clock.fill"
        case .similar: "photo.stack.fill"
        case .space: "chart.pie.fill"
        case .duplicates: "square.on.square.fill"
        case .monitor: "waveform.path.ecg"
        case .activity: "clock.arrow.circlepath"
        case .uninstaller: "square.stack.3d.up.fill"
        case .leftovers: "doc.text.magnifyingglass"
        case .updates: "arrow.down.app.fill"
        case .browser: "globe"
        case .startup: "power"
        case .cloud: "icloud.fill"
        case .ai: "brain"
        case .malware: "shield.lefthalf.filled"
        case .integrity: "checkmark.shield"
        case .privacy: "hand.raised.fill"
        case .downloads: "arrow.down.circle"
        case .ignored: "eye.slash"
        case .mail: "envelope.open"
        case .trash: "trash"
        case .developer: "hammer.fill"
        }
    }
    var color: Color {
        switch self {
        case .duplicates: .purple
        case .space: .teal
        case .files: .orange
        case .similar: .pink
        case .assistant: .indigo
        case .advanced: .orange
        case .developer: .indigo
        default: .ocean
        }
    }
    var searchTerms: String {
        switch self {
        case .overview: "dashboard smart scan home"
        case .assistant: "recommendations schedule reminders automation maintenance background smart scan options"
        case .advanced: "device backups iphone ipad ios simulator runtime archives xcode support installer package cache npm pnpm yarn homebrew pip python go build"
        case .cleanup: "cache logs installers clutter junk"
        case .space: "disk map storage folder what grew volume external drive SSD USB"
        case .downloads: "installers archives documents source app browser origin"
        case .files: "big files unused last used"
        case .duplicates: "identical files copies"
        case .similar: "photos pictures"
        case .monitor: "cpu ram swap helpers background response memory battery cycles health alerts network running apps trends storage growth history"
        case .activity: "history undo restore put back recovery"
        case .uninstaller: "remove delete apps uninstaller reset footprint related files batch"
        case .leftovers: "orphaned files app remnants"
        case .updates: "versions homebrew upgrade batch update all ignore updates schedule sparkle publisher macOS App Store"
        case .startup: "login items launch agents background"
        case .malware: "quarantine clamav antivirus protection threats security downloads history login signatures"
        case .integrity: "signature signing security"
        case .privacy: "permissions reset access"
        case .cloud: "sync cloud files icloud drive google drive dropbox onedrive offline downloads"
        case .browser: "cleanup cache cookies website site data history recent downloads safari chrome firefox edge brave vivaldi chromium"
        case .mail: "attachments email"
        case .developer: "xcode deriveddata docker build cache vm colima lima test runs worktrees environments"
        case .ai: "models ollama hugging face lm studio codex claude cursor gemini assistants"
        case .ignored: "exclude exceptions protect"
        case .trash: "bin external drives permanently delete put back recover"
        }
    }
}

extension Scope {
    var page: Page {
        switch self {
        case .cleanup: .cleanup
        case .downloads: .downloads
        case .space: .space
        case .duplicates: .duplicates
        case .files: .files
        case .similar: .similar
        }
    }
    var folder: URL? {
        switch self {
        case .cleanup: nil
        case .downloads: FileManager.default.homeDirectoryForCurrentUser.appending(path: "Downloads", directoryHint: .isDirectory)
        case .space(let root), .duplicates(let root), .files(let root), .similar(let root): root
        }
    }
}

extension Color {
    static let ocean = Color(red: 0.09, green: 0.42, blue: 0.9)
    static let ink = Color(red: 0.03, green: 0.16, blue: 0.29)
}

func bytes(_ count: Int64) -> String {
    count.formatted(.byteCount(style: .file, allowedUnits: .all, spellsOutZero: false))
}

func shortPath(_ url: URL) -> String {
    (url.path as NSString).abbreviatingWithTildeInPath
}

func reveal(_ url: URL) {
    NSWorkspace.shared.activateFileViewerSelecting([url])
}
