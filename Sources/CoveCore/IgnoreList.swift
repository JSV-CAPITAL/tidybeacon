import Foundation

public struct IgnoreList: Hashable, Sendable {
    private static let defaultsKey = "ignoredPaths"
    private var entries: [[String]: String] = [:]

    public init() {}

    public init(defaults: UserDefaults) {
        self.init(paths: defaults.array(forKey: Self.defaultsKey) ?? [])
    }

    init(paths: [Any]) {
        for case let path as String in paths where path.hasPrefix("/") {
            insert(URL(filePath: path, directoryHint: .notDirectory))
        }
    }

    var paths: [String] { entries.values.sorted() }
    public var urls: [URL] { paths.map { URL(filePath: $0, directoryHint: .notDirectory) } }

    public func save(to defaults: UserDefaults) {
        defaults.set(paths, forKey: Self.defaultsKey)
    }

    public mutating func insert(_ url: URL) {
        guard let key = Self.key(url), !key.isEmpty, entries[key] == nil else { return }
        entries[key] = url.path
    }

    public mutating func remove(_ url: URL) {
        guard let key = Self.key(url) else { return }
        entries.removeValue(forKey: key)
    }

    public func contains(_ url: URL) -> Bool {
        guard !entries.isEmpty, var key = Self.key(url) else { return false }
        while !key.isEmpty {
            if entries[key] != nil { return true }
            key.removeLast()
        }
        return false
    }

    // Moving a whole folder would also move any excluded child.
    public func overlaps(_ url: URL) -> Bool {
        guard !entries.isEmpty, let key = Self.key(url) else { return false }
        return entries.keys.contains { key.starts(with: $0) || $0.starts(with: key) }
    }

    private static func key(_ url: URL) -> [String]? {
        guard url.isFileURL, (url.host() ?? "").isEmpty, url.query() == nil, url.fragment() == nil else { return nil }
        let path = url.path
        guard path.hasPrefix("/"), !path.hasPrefix("//"), !path.contains("\0") else { return nil }
        // Swift compares canonical Unicode equivalents. Fold case without resolving links or touching disk.
        let folded = path.folding(options: .caseInsensitive, locale: nil)
        let parts = (folded as NSString).pathComponents.filter { $0 != "/" }
        guard !parts.contains("."), !parts.contains("..") else { return nil }
        return parts
    }
}
