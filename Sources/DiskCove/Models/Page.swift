import SwiftUI
import CoveCore

enum Page: String, Identifiable, CaseIterable {
    case overview = "Overview"
    case cleanup = "Quick Cleanup"
    case space = "Space Explorer"
    case duplicates = "Duplicates"
    case monitor = "System Monitor"
    case activity = "Activity"
    case uninstaller = "Uninstaller"
    case developer = "Developer"
    case files = "Large & Old"
    case similar = "Similar Images"
    case leftovers = "Leftovers"
    case updates = "App Updates"
    case browser = "Browser Cleanup"
    case startup = "Startup Items"
    case cloud = "iCloud Drive"
    case ai = "AI Storage"
    case integrity = "App Integrity"
    case privacy = "App Privacy"
    case downloads = "Downloads"
    case ignored = "Ignore List"
    case mail = "Mail Downloads"
    case trash = "Trash Review"

    var id: Self { self }
    static var tools: [Page] { [.cleanup, .space, .duplicates] }
    var icon: String {
        switch self {
        case .overview: "square.grid.2x2.fill"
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
        case .developer: .indigo
        default: .ocean
        }
    }
    var summary: String {
        switch self {
        case .cleanup: "Review old caches, logs and installers."
        case .space: "See what takes up space and what grew."
        case .duplicates: "Compare files and choose which copies to keep."
        default: ""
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
