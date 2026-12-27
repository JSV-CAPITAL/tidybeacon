import CryptoKit
import Foundation

public extension SmartCleanup {
    static func target(_ text: String, gigabytes: Bool) -> Int64? {
        guard let number = Int64(text.trimmingCharacters(in: .whitespaces)), number > 0 else { return nil }
        let (target, overflow) = number.multipliedReportingOverflow(by: gigabytes ? 1_000_000_000 : 1_000_000)
        return overflow ? nil : target
    }

    /// Retain the scanner's non-overlapping entries. Build products and personal files always need review.
    var ranked: [Section] {
        sections.sorted {
            if $0.id.recommended != $1.id.recommended { return $0.id.recommended }
            return $0.bytes != $1.bytes ? $0.bytes > $1.bytes : $0.id.rawValue < $1.id.rawValue
        }
    }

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
        let components = settings.map { $0 ? "1" : "0" } + folders.map(\.path).sorted() + ["ignore"] + rules.paths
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
