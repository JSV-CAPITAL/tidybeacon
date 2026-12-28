import SwiftUI
import CoveCore

enum Page: String, Identifiable, CaseIterable {
    case overview = "Smart Care"
    case cleanup = "Quick Cleanup"
    case space = "Space Explorer"
    case duplicates = "Duplicates"
    case monitor = "System Monitor"
    case activity = "Activity"
    case uninstaller = "App Manager"
    case developer = "Developer"
    case files = "Large & Old"
    case similar = "Similar Images"
    case photos = "Apple Photos"
    case leftovers = "Leftovers"
    case updates = "App Updates"
    case browser = "Browser Privacy"
    case startup = "Background Items"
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
        case .cleanup: "paintbrush"
        case .files: "doc.badge.clock.fill"
        case .similar: "photo.stack.fill"
        case .photos: "photo.on.rectangle.angled"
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
    var color: Color { .ocean }
    var searchTerms: String {
        switch self {
        case .overview: "dashboard smart scan coverage retry home overview cleanup planner free up goal smart insights explain this item"
        case .assistant: "recommendations schedule reminders automation maintenance background smart scan options trash reminders"
        case .advanced: "cleanup rules system junk preferences app cache rustup device backups iphone ipad ios simulator runtime archives xcode support installer package cache npm pnpm yarn homebrew pip python go build"
        case .cleanup: "cache logs installers clutter junk smart insights explain this item"
        case .space: "disk map storage folder what grew baselines nested folders volume external drive SSD USB"
        case .downloads: "installers archives documents source app browser origin"
        case .files: "big files unused last used screenshots screen captures screen recordings"
        case .duplicates: "identical files copies"
        case .similar: "photos pictures screenshots quality resolution sharpness folder"
        case .photos: "photo library similar images icloud pictures screenshots"
        case .monitor: "cpu ram swap helpers background worker groups response unresponsive incidents performance disk writes memory battery cycles health alerts network running apps trends storage growth recurring growth compare apfs volumes history disk health diagnostics apfs smart status snapshots purgeable time machine devices accessories external drives eject"
        case .activity: "history undo cleanup restore put back recovery center space recovery"
        case .uninstaller: "applications dashboard installed outdated unused installers remove delete apps uninstaller reset footprint related files batch duplicate versions copies extensions"
        case .leftovers: "orphaned files app remnants"
        case .updates: "resume queue quit and update versions homebrew upgrade batch update all ignore updates schedule sparkle publisher macOS App Store"
        case .startup: "startup items login items launch agents background helpers extensions orphans"
        case .malware: "quarantine clamav antivirus protection threats security downloads history login signatures"
        case .integrity: "signature signing security"
        case .privacy: "permissions reset access"
        case .cloud: "sync cloud files icloud drive google drive dropbox onedrive offline downloads accounts verified duplicates online only compare folder"
        case .browser: "browser care tabs cleanup cache cookies website site data history recent downloads safari chrome firefox edge brave vivaldi chromium"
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

func bytes(_ count: Int64) -> String {
    count.formatted(.byteCount(style: .file, allowedUnits: .all, spellsOutZero: false))
}

func shortPath(_ url: URL) -> String {
    (url.path as NSString).abbreviatingWithTildeInPath
}

func reveal(_ url: URL) {
    NSWorkspace.shared.activateFileViewerSelecting([url])
}
