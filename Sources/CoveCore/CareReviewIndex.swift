import Foundation

/// A snapshot for review only. The original sections still own eligibility and move order.
public struct CareReviewIndex: Sendable {
    public enum Order: String, CaseIterable, Sendable {
        case original, size, name, age
    }

    public struct Filter: Equatable, Sendable {
        public var category: SmartCleanup.Category?
        public var search: String
        public var order: Order

        public init(category: SmartCleanup.Category? = nil, search: String = "", order: Order = .original) {
            self.category = category
            self.search = search
            self.order = order
        }
    }

    public struct Row: Identifiable, Sendable {
        public let section: Int
        public let item: SmartCleanup.Entry
        public let source: String?
        public var id: URL { item.url }
        public var modified: Date? {
            guard let date = item.previewFile?.modified ?? item.tool?.modified, date != .distantPast else { return nil }
            return date
        }
    }

    private var rows = [Row]()
    private var categories = [SmartCleanup.Category]()
    private var seen = Set<URL>()
    private let rules: IgnoreList

    public init(sections: [SmartCleanup.Section], ignoring rules: IgnoreList) async throws {
        self.rules = rules
        try await append(sections[...])
    }

    /// Only accept the next consecutive pages from the same immutable preview.
    public mutating func append(_ pages: ArraySlice<SmartCleanup.Section>) async throws {
        guard pages.startIndex == categories.count else { throw CareRetryError.settingsChanged }
        var buffer = [UInt8](repeating: 0, count: 512)
        for index in pages.indices {
            let section = pages[index]
            categories.append(section.id)
            let downloads = section.home.appending(path: "Downloads").pathComponents
            for item in section.items {
                try Task.checkCancellation()
                guard seen.insert(item.url).inserted, !rules.overlaps(item.url) else { continue }
                var source: String?
                switch section.id {
                case .xcode: source = "Xcode"
                case .mail: source = "Mail"
                case .browser, .advanced: source = item.tool?.label
                case .logs, .caches:
                    let kind: Kind = section.id == .logs ? .logs : .caches
                    let root = section.home.appending(path: kind.path).pathComponents
                    let parts = item.url.pathComponents
                    if parts.starts(with: root), parts.count > root.count + 1 { source = parts[root.count] }
                default:
                    if let file = item.previewFile, file.url.pathComponents.starts(with: downloads),
                       case .app(let label) = Downloads.source(of: file, buffer: &buffer) {
                        source = label
                    }
                }
                rows.append(Row(section: index, item: item, source: source))
            }
        }
    }

    /// A page edit can only affect matching rows. Recount hidden marks when the filter changes.
    public func review(_ filter: Filter, picks: [URL: Int64], anchor: URL?) async throws
        -> (rows: [Row], hidden: Int, offset: Int?) {
        let rows = try await results(for: filter)
        var hidden = picks.count
        var offset: Int?
        if hidden > 0 || anchor != nil {
            for (index, row) in rows.enumerated() {
                try Task.checkCancellation()
                if picks[row.id] != nil { hidden -= 1 }
                if row.id == anchor { offset = index }
            }
        }
        return (rows, hidden, offset)
    }

    public func results(for filter: Filter) async throws -> [Row] {
        let query = filter.search.trimmingCharacters(in: .whitespacesAndNewlines)
        var filtered = try rows.filter { row in
            try Task.checkCancellation()
            guard filter.category == nil || categories[row.section] == filter.category else { return false }
            return query.isEmpty || row.item.title.localizedStandardContains(query)
                || row.item.url.path.localizedStandardContains(query)
                || row.source?.localizedStandardContains(query) == true
        }
        guard filter.order != .original else { return filtered }
        // Stable sorting keeps equal keys in scan order. Unknown dates go last.
        try filtered.sort { a, b in
            try Task.checkCancellation()
            switch filter.order {
            case .original: return false
            case .size: return a.item.bytes > b.item.bytes
            case .name: return a.item.url.lastPathComponent.localizedStandardCompare(b.item.url.lastPathComponent) == .orderedAscending
            case .age: return (a.modified ?? .distantFuture) < (b.modified ?? .distantFuture)
            }
        }
        return filtered
    }
}
