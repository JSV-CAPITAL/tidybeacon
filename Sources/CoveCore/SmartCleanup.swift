import Foundation

/// Only Trash operations participate. Each section keeps its own move-time checks.
public struct SmartCleanup: Sendable {
    public enum Category: String, Sendable {
        case caches = "App caches"
        case logs = "Old logs"
        case copies = "Extra copies in Downloads"
        case personalCopies = "Extra copies in selected folders"
        case largeFiles = "Large or old files"
        case advanced = "Advanced Cleanup"
        case browser = "Browser caches"
        case installers = "Installers"
        case xcode = "Xcode build data"
        case mail = "Mail downloads"

        public var recommended: Bool { self == .caches || self == .logs }
    }

    public struct Entry: Identifiable, Sendable {
        public var id: URL { url }
        public let url: URL
        public let bytes: Int64
        public let title: String
        public let previewFile: FileItem?
        public let keeper: FileItem?
        let tool: ToolItem?
        let advancedKind: AdvancedStorage.Kind?
        var recurring = false

        static func files(_ items: [FileItem], keeping: [URL: FileItem] = [:]) -> [Entry] {
            items.map { Entry(url: $0.url, bytes: $0.allocated, title: $0.url.lastPathComponent,
                              previewFile: $0, keeper: keeping[$0.url], tool: nil, advancedKind: nil) }
        }

        static func tool(_ item: ToolItem, _ kind: AdvancedStorage.Kind? = nil) -> Entry? {
            guard let bytes = item.bytes, bytes > 0 else { return nil }
            return Entry(url: item.url, bytes: bytes, title: item.label, previewFile: nil, keeper: nil,
                         tool: item, advancedKind: kind)
        }
    }

    public struct Section: Identifiable, Sendable {
        public static let pageSize = 64
        public let id: Category
        public let items: [Entry]
        public let bytes: Int64
        let home: URL
        // Early copies need the original roots even while the final plan is unavailable.
        var copyRoots: [(url: URL, stamp: Stamp)] = []
    }

    public let sections: [Section]
    public let count: Int
    public let bytes: Int64
    private let smart: SmartReport

    init(smart: SmartReport, browsers: [ToolItem], mail: [ToolItem], advanced: [AdvancedStorage.Entry] = [],
         observations: [AdvancedStorage.CacheHistory] = [], xcodeBusy: Bool = false) throws {
        self.smart = smart
        var seen = Set<String>()
        var sections = [Section]()
        // A selected cache owns the whole tree. Never offer individual files within it.
        func key(_ url: URL) -> String { url.path.folding(options: .caseInsensitive, locale: nil) }
        let roots = Set((browsers + smart.xcode + advanced.compactMap(\.selection)).map { key($0.url) })
        // Retain every protected copy even if a second inventory offers the file or its enclosing folder.
        var protected = Set<String>()
        func protect(_ file: FileItem) throws {
            try Task.checkCancellation()
            let path = key(file.url)
            guard protected.insert(path).inserted else { return }
            var parent = path[...]
            while let slash = parent.lastIndex(of: "/") {
                parent = parent[..<slash]
                if roots.contains(String(parent)) { protected.insert(String(parent)) }
            }
        }
        for group in smart.suggestions where group.id == .copies {
            for file in group.keepers.values { try protect(file) }
        }
        for file in smart.duplicates?.duplicateCoverage?.unreadable ?? [] { try protect(file) }
        for group in smart.duplicates?.groups ?? [] where group.copyProtection != nil {
            for file in group.files { try protect(file) }
        }
        let shortestRoot = roots.map(\.utf8.count).min() ?? Int.max
        func append(_ category: Category, _ entries: [Entry]) throws {
            let items = try entries.filter { entry in
                try Task.checkCancellation()
                let path = key(entry.url)
                guard !protected.contains(path) else { return false }
                var parent = path[...]
                while parent.utf8.count > shortestRoot, let slash = parent.lastIndex(of: "/") {
                    parent = parent[..<slash]
                    if roots.contains(String(parent)) { return false }
                }
                return seen.insert(path).inserted
            }
            guard !items.isEmpty else { return }
            sections.append(Section(id: category, items: items, bytes: items.reduce(0) { $0 + $1.bytes }, home: smart.cleanup.home))
        }
        for group in smart.suggestions {
            let category: Category
            switch group.id {
            case .caches: category = .caches
            case .logs: category = .logs
            case .copies: category = Self.copyCategory(smart.coverage, downloads: smart.downloads)
            default: continue
            }
            try append(category, Entry.files(group.files, keeping: group.keepers))
        }
        let repeated = Set(observations.filter { ($0.reappeared ?? 0) > 0 }.map(\.app))
        let tools = advanced.compactMap { entry -> Entry? in
            guard let tool = entry.selection, var item = Entry.tool(tool, entry.kind) else { return nil }
            item.recurring = entry.kind == .app && repeated.contains { tool.label.hasPrefix($0 + " · ") }
            return item
        }
        try append(.advanced, tools.sorted(by: Entry.preferCache))
        try append(.browser, browsers.compactMap { Entry.tool($0) })
        try append(.installers, Entry.files(smart.cleanup.groups.filter { $0.kind == .installers }.flatMap(\.files)))
        if !xcodeBusy { try append(.xcode, smart.xcode.compactMap { Entry.tool($0) }) }
        try append(.mail, mail.compactMap { Entry.tool($0) })
        if let report = smart.files, smart.largeOrOld.count > 0 {
            // A second cleanup category must never offer a keeper from either comparison.
            var compared = Set<URL>()
            for group in (smart.duplicates?.groups ?? []) + (smart.similar?.groups ?? []) {
                try Task.checkCancellation()
                compared.formUnion(group.files.map(\.url))
            }
            let offsets = try smart.candidateOffsets ?? report.files.indices.filter {
                try Task.checkCancellation()
                return FileQuery.Filter.candidates.includes(report.files[$0], on: report.date)
            }
            let candidates = try offsets.compactMap { index -> FileItem? in
                try Task.checkCancellation()
                let file = report.files[index]
                return compared.contains(file.url) || Downloads.category(of: file) == .installers ? nil : file
            }
            try append(.largeFiles, Entry.files(candidates))
        }
        self.sections = sections
        count = seen.count
        bytes = sections.reduce(0) { $0 + $1.bytes }
    }

    static func copyCategory(_ coverage: [SmartReport.Folder], downloads: Report?) -> Category {
        coverage.count == 1 && downloads != nil ? .copies : .personalCopies
    }

    public func plan(selecting selection: Set<URL>) -> Plan? {
        guard !selection.isEmpty else { return nil }
        var files = Set<URL>()
        var installers = Set<URL>()
        var groups = [Section]()
        var plans = [TrashPlan]()
        for section in sections {
            let items = section.items.filter { selection.contains($0.url) }
            guard !items.isEmpty else { continue }
            if [.caches, .logs, .copies, .personalCopies].contains(section.id) { files.formUnion(items.map(\.url)) }
            if section.id == .largeFiles {
                guard let report = smart.files, let plan = TrashPlan(report: report, selection: Set(items.map(\.url)))
                else { return nil }
                plans.append(plan)
            }
            if section.id == .installers { installers.formUnion(items.map(\.url)) }
            let comparing = section.id == .copies || section.id == .personalCopies
            groups.append(Section(id: section.id, items: items, bytes: items.reduce(0) { $0 + $1.bytes }, home: section.home,
                                  copyRoots: comparing ? smart.duplicates?.folders ?? [] : []))
        }
        guard groups.reduce(0, { $0 + $1.items.count }) == selection.count else { return nil }
        if !files.isEmpty {
            guard let plan = TrashPlan(smart: smart, selection: files),
                  plan.keepers.values.allSatisfy({ !selection.contains($0.url) }) else { return nil }
            plans.append(plan)
        }
        if !installers.isEmpty {
            guard let plan = TrashPlan(report: smart.cleanup, selection: installers) else { return nil }
            plans.append(plan)
        }
        return Plan(sections: groups, count: selection.count, filePlans: plans, home: smart.cleanup.home)
    }

    public struct Plan: Sendable {
        public let sections: [Section]
        public let count: Int
        public var bytes: Int64 { sections.reduce(0) { $0 + $1.bytes } }
        let filePlans: [TrashPlan]
        fileprivate let home: URL

        public func conflicts(with ignored: IgnoreList) -> Bool {
            sections.contains { group in group.items.contains {
                ignored.overlaps($0.url) || $0.keeper.map { ignored.contains($0.url) } == true
            } }
        }

        public func clean(ignoring ignored: IgnoreList, browsers: BrowserStorage, xcode: XcodeStorage,
                          mail: MailDownloads, isRunning: @Sendable (String) -> Bool, xcodeIsBusy: @Sendable () -> Bool,
                          shouldStop: @Sendable () -> Bool, record: @Sendable (ActivityRecord) -> Void = { _ in },
                          progress: @Sendable (Int, String) -> Void) -> [ActivityRecord] {
            execute(ignoring: ignored, browsers: browsers, xcode: xcode, mail: mail,
                    isRunning: isRunning, xcodeIsBusy: xcodeIsBusy, shouldStop: shouldStop,
                    record: record, progress: progress, moveFile: TrashRecovery.trash, moveFolder: TrashRecovery.moveToTrash)
        }

        func execute(ignoring ignored: IgnoreList, browsers: BrowserStorage, xcode: XcodeStorage,
                     mail: MailDownloads, isRunning: (String) -> Bool, xcodeIsBusy: () -> Bool,
                     shouldStop: () -> Bool, record: (ActivityRecord) -> Void = { _ in }, progress: (Int, String) -> Void,
                     moveFile: (URL) throws -> TrashRecovery?, moveFolder: (URL) throws -> URL?) -> [ActivityRecord] {
            var records = [ActivityRecord]()
            for plan in filePlans {
                let offset = records.count
                let results = plan.process(ignoring: ignored, shouldStop: shouldStop, record: { receipt in
                    let entry = ActivityRecord.file(receipt)
                    records.append(entry)
                    record(entry)
                }, progress: {
                    progress(offset + $0, "Moving selected files to Trash")
                }, move: moveFile)
                if results.count < plan.files.count { return records }
            }
            for section in sections {
                for entry in section.items {
                    guard let item = entry.tool else { continue }
                    if shouldStop() { return records }
                    let phase = "Checking \(section.id.rawValue.lowercased())"
                    progress(records.count, phase)
                    let results: [ToolReceipt]
                    if ignored.overlaps(item.url) {
                        results = [ToolReceipt(item: item, failure: "Protected by the Ignore List.")]
                    } else {
                        switch section.id {
                        case .advanced:
                            results = AdvancedStorage(home: home).clean([item], ignoring: ignored, isRunning: isRunning,
                                                                        moveFile: moveFile, moveFolder: moveFolder)
                        case .browser: results = browsers.clean([item], isRunning: isRunning, move: moveFolder)
                        case .xcode: results = xcode.clean([item], isBusy: xcodeIsBusy, move: moveFolder)
                        case .mail: results = mail.clean([item], isRunning: isRunning, move: moveFile)
                        default: continue
                        }
                    }
                    for result in results {
                        let entry = ActivityRecord.tool(result)
                        records.append(entry)
                        record(entry)
                    }
                    progress(records.count, phase)
                }
            }
            return records
        }
    }
}

public extension ActivityRecord {
    static func file(_ result: Receipt) -> Self {
        var record = Self(.trash, title: result.file.url.lastPathComponent, detail: result.file.url.path,
                          bytes: result.file.allocated, failure: result.failure, receipt: result.recovery)
        record.fileUseFailure = result.fileUseFailure
        return record
    }

    static func tool(_ result: ToolReceipt) -> Self {
        var record = Self(.trash, title: result.recovery?.original.lastPathComponent ?? result.item.label,
                          detail: result.item.url.path, bytes: result.item.bytes, failure: result.failure, receipt: result.recovery)
        record.fileUseFailure = result.fileUseFailure
        return record
    }
}
