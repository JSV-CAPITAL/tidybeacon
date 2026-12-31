import Foundation

/// A snapshot for review only. The original sections still own eligibility and move order.
public actor CareReviewIndex {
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

    public final class Row: Identifiable, Sendable {
        public let section: SmartCleanup.Section
        public let item: SmartCleanup.Entry
        public let source: String?
        fileprivate let filename: String
        fileprivate let searchKey: String

        fileprivate init(section: SmartCleanup.Section, item: SmartCleanup.Entry, source: String?, locale: Locale) {
            self.section = section
            self.item = item
            self.source = source
            filename = item.url.lastPathComponent
            // The path already contains the filename. Keep labels separate so a query can't span fields.
            var fields = item.url.path
            if item.title != filename { fields += "\0" + item.title }
            if let source { fields += "\0" + source }
            searchKey = CareReviewIndex.fold(fields, locale: locale)
        }
        public var id: URL { item.url }
        public var modified: Date? {
            guard let date = item.previewFile?.modified ?? item.tool?.modified, date != .distantPast else { return nil }
            return date
        }
    }

    private var rows = [Row]()
    private var sectionCount = 0
    private var seen = Set<URL>()
    private let rules: IgnoreList
    private let locale = Locale.current
    private var previous: (filter: Filter, count: Int, matches: [Row])?

    private static func fold(_ text: String, locale: Locale) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: locale)
    }

    public init(ignoring rules: IgnoreList) {
        self.rules = rules
    }

    public init(sections: [SmartCleanup.Section], ignoring rules: IgnoreList) async throws {
        self.rules = rules
        try append(sections[...])
    }

    /// Only accept the next consecutive pages from the same immutable preview.
    public func append(_ pages: ArraySlice<SmartCleanup.Section>) throws {
        guard pages.startIndex == sectionCount else { throw CareRetryError.settingsChanged }
        var buffer = [UInt8](repeating: 0, count: 512)
        for section in pages {
            let start = rows.count
            let downloads = section.home.appending(path: "Downloads").pathComponents
            let kind: Kind = section.id == .logs ? .logs : .caches
            let root = section.home.appending(path: kind.path).pathComponents
            for item in section.items {
                if Task.isCancelled {
                    // A new keystroke can interrupt a page. Keep only whole pages for the next request.
                    while rows.count > start { seen.remove(rows.removeLast().id) }
                    throw CancellationError()
                }
                guard !rules.overlaps(item.url), seen.insert(item.url).inserted else { continue }
                var source: String?
                switch section.id {
                case .xcode: source = "Xcode"
                case .mail: source = "Mail"
                case .browser, .advanced: source = item.tool?.label
                case .logs, .caches:
                    let parts = item.url.pathComponents
                    if parts.starts(with: root), parts.count > root.count + 1 { source = parts[root.count] }
                default:
                    if let file = item.previewFile, file.url.pathComponents.starts(with: downloads),
                       case .app(let label) = Downloads.source(of: file, buffer: &buffer) {
                        source = label
                    }
                }
                rows.append(Row(section: section, item: item, source: source, locale: locale))
            }
            sectionCount += 1
        }
    }

    /// A page edit can only affect matching rows. Recount hidden marks when the filter changes.
    public func review(_ filter: Filter, picks: [URL: Int64], anchor: URL?,
                       including sections: [SmartCleanup.Section]? = nil) throws
        -> (rows: [Row], hidden: Int, offset: Int?) {
        if let sections {
            guard sections.count >= sectionCount else { throw CareRetryError.settingsChanged }
            try append(sections[sectionCount...])
        }
        let rows = try results(for: filter)
        var hidden = picks.count
        var offset: Int?
        if hidden > 0 || anchor != nil {
            for (index, row) in rows.enumerated() {
                try Task.checkCancellation()
                if picks[row.id] != nil { hidden -= 1 }
                if row.id == anchor { offset = index }
                if hidden == 0 && (anchor == nil || offset != nil) { break }
            }
        }
        return (rows, hidden, offset)
    }

    public func results(for request: Filter) throws -> [Row] {
        try Task.checkCancellation()
        var filter = request
        filter.search = Self.fold(request.search.trimmingCharacters(in: .whitespacesAndNewlines), locale: locale)
        if filter.search.contains("\0") { return [] }
        func matches(_ row: Row) throws -> Bool {
            try Task.checkCancellation()
            guard filter.category == nil || row.section.id == filter.category else { return false }
            return filter.search.isEmpty || row.searchKey.contains(filter.search)
        }

        // A narrower query can only remove existing matches. Incoming pages are the only rows to sort.
        var start = 0
        var found = [Row]()
        if let previous, previous.filter.order == filter.order,
           previous.filter.category == nil || previous.filter.category == filter.category,
           previous.filter.search.isEmpty || filter.search.contains(previous.filter.search) {
            found = previous.filter == filter ? previous.matches : try previous.matches.filter(matches)
            start = previous.count
        }
        var added = try rows[start...].filter(matches)
        func precedes(_ a: Row, _ b: Row) throws -> Bool {
            try Task.checkCancellation()
            switch filter.order {
            case .original: return false
            case .size: return a.item.bytes > b.item.bytes
            case .name: return a.filename.localizedStandardCompare(b.filename) == .orderedAscending
            case .age: return (a.modified ?? .distantFuture) < (b.modified ?? .distantFuture)
            }
        }
        if filter.order != .original { try added.sort(by: precedes) }
        if found.isEmpty {
            found = added
        } else if !added.isEmpty {
            // Prefer the earlier page for equal sort keys, matching a stable sort of the final scan.
            if filter.order == .original {
                found.append(contentsOf: added)
            } else {
                var merged = [Row]()
                merged.reserveCapacity(found.count + added.count)
                var incoming = added[...]
                for row in found {
                    while let next = incoming.first, try precedes(next, row) {
                        merged.append(incoming.removeFirst())
                    }
                    merged.append(row)
                }
                merged.append(contentsOf: incoming)
                found = merged
            }
        }
        previous = (filter, rows.count, found)
        return found
    }
}
