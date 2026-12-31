import CryptoKit
import Foundation

private extension SmartCleanup.Category {
    var priority: Int {
        switch self {
        case .caches, .logs: 0
        case .browser, .xcode: 1
        case .advanced, .installers: 2
        case .mail, .copies, .personalCopies, .largeFiles: 3
        }
    }
}

public extension SmartCleanup {
    static func target(_ text: String, gigabytes: Bool) -> Int64? {
        guard let number = Int64(text.trimmingCharacters(in: .whitespaces)), number > 0 else { return nil }
        let (target, overflow) = number.multipliedReportingOverflow(by: gigabytes ? 1_000_000_000 : 1_000_000)
        return overflow ? nil : target
    }

    struct RebuildOption: Identifiable, Sendable {
        public let category: Category
        public let item: Entry
        public var id: URL { item.url }
    }

    struct GoalReview: Sendable {
        public let ranked: [Section]
        public let selected: Int64
        public let recommended: Int64
        public let manual: Int64
        public let shortfall: Int64
        public let next: Category?
        public let rebuildOptions: [RebuildOption]
    }

    /// Only count the unified inventory. Individual tool estimates and outstanding Trash
    /// receipts can overlap other reviews and never reduce the measured goal.
    func review(remaining: Int64?, selecting picks: [URL: Int64]) -> GoalReview {
        var selected: Int64 = 0
        var recommended: Int64 = 0
        var available = [Category: Int64]()
        for section in sections {
            let picked = picks.isEmpty ? 0 : section.items.reduce(Int64(0)) { total, item in
                total + (picks[item.url] == item.bytes ? item.bytes : 0)
            }
            selected += picked
            available[section.id] = section.bytes - picked
            if section.id.recommended { recommended += section.bytes - picked }
        }
        let gap = max(0, (remaining ?? Int64.max) - selected)
        let ranked = sections.sorted { left, right in
            if left.id.priority != right.id.priority { return left.id.priority < right.id.priority }
            let a = left.bytes, b = right.bytes
            return a == b ? left.id.rawValue < right.id.rawValue : a > b
        }
        // Prefer a smaller review that could close the gap within the same risk tier.
        let next = ranked.filter { available[$0.id, default: 0] > 0 }.min { left, right in
            if left.id.priority != right.id.priority { return left.id.priority < right.id.priority }
            let a = available[left.id, default: 0], b = available[right.id, default: 0]
            return min(a, b) >= gap ? a < b : a > b
        }
        let unmet = max(0, (remaining ?? 0) - selected - recommended)
        let options = unmet > 0 ? rebuildOptions(gap: unmet, excluding: picks) : []
        return GoalReview(ranked: ranked, selected: selected, recommended: recommended,
                          manual: bytes - selected - recommended, shortfall: max(0, (remaining ?? 0) - bytes),
                          next: gap == 0 ? nil : next?.id, rebuildOptions: options)
    }

    // One alternative per tool, drawn only from the deduplicated scan. They remain manual.
    private func rebuildOptions(gap: Int64, excluding picks: [URL: Int64]) -> [RebuildOption] {
        func better(_ a: Entry, _ b: Entry) -> Bool {
            if a.bytes == b.bytes { return a.url.path < b.url.path }
            return min(a.bytes, b.bytes) >= gap ? a.bytes < b.bytes : a.bytes > b.bytes
        }
        return sections.compactMap { section -> RebuildOption? in
            guard section.id == .browser || section.id == .xcode || section.id == .advanced else { return nil }
            let items = section.items.lazy.filter { item in
                guard picks[item.url] == nil, item.tool?.retryIdentity != nil else { return false }
                if section.id == .browser { return BrowserStorage(home: section.home).browser(for: item.url) != nil }
                if section.id == .advanced { return item.advancedKind == .app }
                // Xcode logs can contain unique diagnostics.
                return item.url.lastPathComponent != "Logs" && XcodeStorage(home: section.home).isOutputPath(item.url)
            }
            let best = section.id == .advanced ? items.min(by: Entry.preferCache) : items.min(by: better)
            guard let item = best else { return nil }
            return RebuildOption(category: section.id, item: item)
        }.sorted { better($0.item, $1.item) }
    }

    var ranked: [Section] { review(remaining: nil, selecting: [:]).ranked }

    /// Selections are additive. Cap suggestions at the first whole file that reaches the goal.
    func recommending(upTo goal: Int64?, keeping selected: [URL: Int64]) -> [URL: Int64] {
        let candidates = sections.filter(\.id.recommended).flatMap(\.items)
        var next = selected
        var remaining = goal.map { $0 - selected.values.reduce(0, +) } ?? Int64.max
        guard remaining > 0 else { return next }
        for item in candidates.sorted(by: { $0.bytes > $1.bytes }) where next[item.url] == nil && item.bytes > 0 {
            next[item.url] = item.bytes
            remaining -= item.bytes
            if remaining <= 0 { break }
        }
        return next
    }
}

/// A comparison is informational only. No paths or selections can be recovered from a summary.
public struct CleanupSnapshot: Codable, Identifiable, Sendable {
    public struct Amount: Codable, Sendable {
        public let count: Int
        public let bytes: Int64
    }

    public let date: Date
    public var id: Date { date }
    public let background: Bool
    public var partial: Bool { !incomplete.isEmpty }
    private let incomplete: Set<String>
    public let total: Amount
    private let scope: Data
    private let groups: [String: Amount]

    public init(report: CareReport, background: Bool, ignoring rules: IgnoreList) {
        self.init(cleanup: report.cleanup, date: report.date, background: background, options: report.options,
                  folders: report.smart.coverage.map(\.id), rules: rules, checks: report.checks)
    }

    init(cleanup: SmartCleanup, date: Date, background: Bool, options: CareOptions,
         folders: [URL], rules: IgnoreList, checks: [CareCheck]) {
        self.date = date
        self.background = background
        total = Amount(count: cleanup.count, bytes: cleanup.bytes)
        groups = Dictionary(uniqueKeysWithValues: cleanup.sections.map {
            ($0.id.rawValue, Amount(count: $0.items.count, bytes: $0.bytes))
        })
        let scopeChecks = checks.filter { $0.id != .trash && ($0.category == .cleanup || $0.category == .storage) }
        incomplete = Set(scopeChecks.filter { $0.status == .partial || $0.status == .unavailable }.map(\.id.rawValue))
        let settings = [background, options.includeMail, options.includeSimilar, options.includeAdvanced]
        var components = settings.map { $0 ? "1" : "0" } + folders.map(\.path).sorted() + ["ignore"] + rules.paths
        switch options.copySelection {
        case .oldest: break
        case .newest: components.append("keepNewest")
        case .preferred(let folder): components += ["keepInFolder", folder.path]
        }
        scope = Data(SHA256.hash(data: Data(components.joined(separator: "\0").utf8)))
    }

    public func previous(in history: [Self], for category: SmartCleanup.Category? = nil) -> Self? {
        func complete(_ item: Self) -> Bool {
            let required: [CareTool]
            switch category {
            case .caches, .logs, .installers: required = [.cleanup, .advanced]
            case .copies, .personalCopies: required = [.files, .duplicates]
            case .largeFiles: required = [.files, .duplicates, .similar]
            case .advanced: required = [.advanced]
            case .browser: required = [.browser]
            case .xcode: required = [.developer]
            case .mail: required = [.mail]
            case nil: return !item.partial
            }
            return required.allSatisfy { !item.incomplete.contains($0.rawValue) }
        }
        guard complete(self) else { return nil }
        return history.first { $0.date < date && $0.scope == scope && complete($0) }
    }

    public func amount(_ category: SmartCleanup.Category) -> Amount? { groups[category.rawValue] }

    public static func load(from data: Data?) -> [Self] {
        guard let data, data.count <= 64_000, let items = try? JSONDecoder().decode([Self].self, from: data),
              items.count <= 8, Set(items.map(\.date)).count == items.count,
              items.allSatisfy({ item in
                  item.groups.values.allSatisfy { $0.bytes >= 0 && $0.count > 0 } &&
                      item.total.bytes >= 0 && item.total.count >= 0
              }) else { return [] }
        return items.sorted { $0.date > $1.date }
    }
}
