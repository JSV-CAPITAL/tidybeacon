import Foundation

public enum CloudProvider: String, Codable, CaseIterable, Sendable {
    case iCloud = "iCloud Drive"
    case google = "Google Drive"
    case dropbox = "Dropbox"
    case oneDrive = "OneDrive"

    static func client(_ name: String) -> Self? {
        for (prefix, provider) in [("GoogleDrive", Self.google), ("Google Drive", .google),
                                   ("Dropbox", .dropbox), ("OneDrive", .oneDrive)] {
            if name == prefix || name.hasPrefix(prefix + "-") || name.hasPrefix(prefix + " (") { return provider }
        }
        return nil
    }
}

public struct CloudAccount: Hashable, Sendable, Codable {
    public let root: URL
    public let provider: CloudProvider
    public var name: String { provider == .iCloud ? provider.rawValue : root.lastPathComponent }
}

public struct CloudComparison: Sendable {
    public struct Match: Identifiable, Sendable {
        public let cloud: [CloudFile]
        public let local: [FileItem]
        public var id: URL { cloud[0].url }
    }

    public let groups: [Match]
    public let localFolder: URL?
    public let skipped: Int
}

public struct CloudTotals: Sendable {
    public private(set) var local: Int64 = 0
    public private(set) var logical: Int64 = 0
    public private(set) var eligible: Int64 = 0
    public private(set) var online = 0
    public private(set) var pinned = 0
    public private(set) var incomplete = 0
    public private(set) var guided: Int64 = 0
    public private(set) var protected = 0

    mutating func add(_ file: CloudFile) {
        if file.pinned { pinned += 1 }
        else if !file.complete && file.status != .cloudOnly { incomplete += 1 }
        if file.suggested && !file.canRelease { guided += file.allocated }
        local += file.allocated
        logical += file.size
        if file.canRelease { eligible += file.allocated }
        else if file.status == .cloudOnly { online += 1 }
        else { protected += 1 }
    }
}

public struct CloudReport: Sendable {
    public let folder: URL?
    public let files: [CloudFile]
    public let skipped: Int
    public let providers: [CloudProvider: CloudTotals]
    public let accounts: [CloudAccount: CloudTotals]
    public let total: CloudTotals
    public let possibleCopies: Set<URL>
    public internal(set) var comparison: CloudComparison?
    public internal(set) var goalStart: Date?
    public let date = Date()

    public enum Filter: String, Codable, CaseIterable, Sendable {
        case ranked = "Ranked local savings"
        case all = "All files"
        case suggestions = "Online-only suggestions"
        case eligible = "Removable iCloud downloads"
        case large = "On disk · 100 MB or more"
        case old = "On disk · Modified 90+ days ago"
        case copies = "Possible local copies"
    }

    public func matches(_ file: CloudFile, filter: Filter) -> Bool {
        switch filter {
        case .ranked: file.suggested
        case .all: true
        case .suggestions:
            file.suggested &&
                (matches(file, filter: .large) || matches(file, filter: .old))
        case .eligible: file.canRelease
        case .large: file.allocated >= FileQuery.Filter.large.minimumBytes
        case .old: file.allocated > 0 && date.timeIntervalSince(file.modified) >= Double(FileQuery.Filter.old.minimumDays) * 86_400
        case .copies: possibleCopies.contains(file.url)
        }
    }
}
