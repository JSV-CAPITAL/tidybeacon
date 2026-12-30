import Foundation

/// A saved position and identity hints. Only results from a new user-initiated scan can supply candidates.
public struct CareDraft: Identifiable, Sendable {
    public struct Position: Codable, Sendable, Equatable {
        fileprivate let section: String?
        public var category: SmartCleanup.Category? { section.flatMap(SmartCleanup.Category.init(rawValue:)) }
        public let search: String
        public let sort: String
        public let page: Int
        public let anchor: URL?

        public init(category: SmartCleanup.Category? = nil, search: String = "", sort: String = "original",
                    page: Int = 0, anchor: URL? = nil) {
            section = category?.rawValue
            self.search = search
            self.sort = sort
            self.page = page
            self.anchor = anchor
        }
    }

    public struct Review: Sendable {
        public let picks: [URL: Int64]
        public let notice: String
    }

    /// In memory until explicitly saved. Keep just the marked entries and their keeper evidence, never a cleanup plan.
    public struct Stopped: Sendable {
        public let position: Position
        private let picks: [URL: Int64]
        private let sections: [SmartCleanup.Section]
        public var count: Int { picks.count }

        public init(position: Position, picks: [URL: Int64], sections: [SmartCleanup.Section]) {
            self.position = position
            self.picks = picks
            self.sections = sections.compactMap { section in
                let items = section.items.filter { picks[$0.url] == $0.bytes }
                guard !items.isEmpty else { return nil }
                return .init(id: section.id, items: items, bytes: items.reduce(0) { $0 + $1.bytes },
                             home: section.home, copyRoots: section.copyRoots)
            }
        }

        public func save(using scanner: Scanner, options: CareOptions, replacing draft: CareDraft?) async throws -> CareDraft {
            guard !options.isQuick, !picks.isEmpty else { throw CareRetryError.settingsChanged }
            return try await scanner.saveCareDraft(sections: sections, picks: picks, options: options,
                                                   position: position, replacing: draft)
        }

        public func resume(using scanner: Scanner, report: CareReport, browsers: BrowserStorage,
                           isRunning: @Sendable (String) -> Bool) throws -> Review {
            try Task.checkCancellation()
            guard !report.options.isQuick, !report.options.includeUpdates, report.ignored == scanner.ignored,
                  report.smart.cleanup.home == scanner.home,
                  browsers.root == scanner.home.appending(path: Kind.caches.path, directoryHint: .isDirectory)
            else { throw CareRetryError.settingsChanged }
            let valid = try report.retainedPreviewPicks(picks, from: sections, browsers: browsers, isRunning: isRunning)
            let dropped = count - valid.count
            let note = dropped == 0 ? "All marks still match." : "Cleared \(dropped) changed, missing or ineligible marks."
            return Review(picks: valid, notice: "Rechecked \(count) early marks. \(note) Review before confirming cleanup.")
        }
    }

    fileprivate struct Mark: Codable, Sendable {
        let category: String
        let url: URL
        let bytes: Int64
        let file: TrashRetry.Reference?
        let keeper: TrashRetry.Reference?
        let tool: Data?
        let kind: String?

        init(_ item: SmartCleanup.Entry, in section: SmartCleanup.Section, folders: [URL]) throws {
            func pin(_ file: FileItem) throws -> TrashRetry.Reference {
                let root: URL?
                switch section.id {
                case .logs: root = section.home.appending(path: Kind.logs.path, directoryHint: .isDirectory)
                case .caches: root = section.home.appending(path: Kind.caches.path, directoryHint: .isDirectory)
                case .installers:
                    let downloads = section.home.appending(path: Kind.installers.path, directoryHint: .isDirectory)
                    guard file.url.deletingLastPathComponent() == downloads, folders.contains(where: { $0.path == downloads.path })
                    else { throw SpaceInventory.Failure.selection }
                    root = downloads
                default: root = folders.first { file.url.pathComponents.starts(with: $0.pathComponents) }
                }
                guard let root, let info = directoryInfo(root),
                      let reference = TrashRetry.Reference(explorer: file, root: root, directory: Stamp(info)),
                      file.isCurrent() else { throw SpaceInventory.Failure.selection }
                return reference
            }
            category = section.id.rawValue
            url = item.url
            bytes = item.bytes
            file = try item.previewFile.map(pin)
            keeper = try item.keeper.map(pin)
            tool = item.tool?.retryIdentity
            kind = item.advancedKind?.rawValue
        }

        func matches(_ item: SmartCleanup.Entry, in section: SmartCleanup.Section, folders: [URL]) -> Bool {
            guard category == section.id.rawValue, bytes == item.bytes, tool == item.tool?.retryIdentity,
                  kind == item.advancedKind?.rawValue, file?.stamp == item.previewFile?.stamp,
                  keeper?.stamp == item.keeper?.stamp, keeper?.url == item.keeper?.url else { return false }
            for ref in [file, keeper].compactMap({ $0 }) {
                if section.id != .caches && section.id != .logs && !folders.contains(where: { $0.path == ref.root.path }) {
                    return false
                }
                guard ref.matchesFolders() else { return false }
            }
            return true
        }
    }

    fileprivate struct Record: Codable, Sendable {
        var version = 1
        let id: UUID
        let date: Date
        let quick: Bool
        let position: Position
        let marks: [Mark]

        func valid(in home: URL) -> Bool {
            func local(_ url: URL) -> Bool {
                url == URL(filePath: url.path, directoryHint: url.hasDirectoryPath ? .isDirectory : .notDirectory)
                    && url.standardizedFileURL == url && !url.path.contains("\0")
                    && url.pathComponents.starts(with: home.pathComponents)
                    && url.pathComponents.count > home.pathComponents.count
            }
            guard version == 1, position.section == position.category?.rawValue,
                  position.search.utf8.count <= 1024, CareReviewIndex.Order(rawValue: position.sort) != nil,
                  (0...1_000_000).contains(position.page), position.anchor.map(local) != false,
                  marks.count <= BulkCleanup.capacity, Set(marks.map(\.url)).count == marks.count else { return false }
            return marks.allSatisfy { mark in
                guard let category = SmartCleanup.Category(rawValue: mark.category), local(mark.url), mark.bytes >= 0,
                      (mark.keeper != nil) == (category == .copies || category == .personalCopies) else { return false }
                if let file = mark.file {
                    guard file.url == mark.url, mark.tool == nil else { return false }
                    return [file, mark.keeper].compactMap { $0 }.allSatisfy { ref in
                        local(ref.url) && local(ref.root) && ref.url.pathComponents.starts(with: ref.root.pathComponents)
                            && ref.url.pathComponents.count > ref.root.pathComponents.count
                    }
                }
                return mark.tool?.count == 32 && mark.keeper == nil
            }
        }
    }

    fileprivate let record: Record
    fileprivate let stamp: Stamp
    public var id: UUID { record.id }
    public var expires: Date { record.date + 604_800 }
    public var isQuick: Bool { record.quick }
    public var position: Position { record.position }
    public var count: Int { record.marks.count }

    public func resume(using scanner: Scanner, report: CareReport, browsers: BrowserStorage,
                       xcodeIsBusy: @Sendable () -> Bool = XcodeStorage.isBusy,
                       isRunning: @Sendable (String) -> Bool, now: Date = .now) throws -> Review {
        guard try scanner.readCareDraft(now: now)?.stamp == stamp else { throw SupportFile.Failure.stale }
        guard report.date >= record.date, report.smart.cleanup.home == scanner.home, report.ignored == scanner.ignored,
              report.options.isQuick == isQuick, browsers.root == scanner.home.appending(path: Kind.caches.path, directoryHint: .isDirectory)
        else { throw CareRetryError.settingsChanged }
        let folders = isQuick ? [] : report.options.fileFolders ?? [scanner.downloadsRoot]
        let rules = scanner.ignored
        let marks = Dictionary(uniqueKeysWithValues: record.marks.map { ($0.url, $0) })
        var matches = [URL: Int64]()
        var changed = 0
        let excluded = record.marks.count { rules.overlaps($0.url) || $0.keeper.map { rules.overlaps($0.url) } == true }
        for section in report.cleanup.sections {
            for item in section.items {
                try Task.checkCancellation()
                guard let mark = marks[item.url], !rules.overlaps(item.url),
                      mark.keeper.map({ !rules.overlaps($0.url) }) != false else { continue }
                guard mark.matches(item, in: section, folders: folders),
                      item.keeper.map({ marks[$0.url] == nil }) != false else { changed += 1; continue }
                matches[item.url] = item.bytes
            }
        }
        // Recheck the live plan, including transfer markers both before and after a duplicate comparison.
        var picks = [URL: Int64]()
        if let plan = report.cleanup.plan(selecting: Set(matches.keys)), !plan.conflicts(with: rules) {
            picks = try CareReport.recheckPreview(matches, sections: plan.sections, home: scanner.home,
                                                  ignored: rules, browsers: browsers, xcodeIsBusy: xcodeIsBusy, isRunning: isRunning)
            // These sections appear only in the final review. Use the same targeted checks as cleanup retries.
            let advanced = AdvancedStorage(home: scanner.home)
            let mail = MailDownloads(home: scanner.home)
            for section in plan.sections where [.largeFiles, .mail, .advanced].contains(section.id) {
                for item in section.items {
                    try Task.checkCancellation()
                    switch section.id {
                    case .largeFiles:
                        guard let file = marks[item.url]?.file?.refresh(.files, scanner: scanner, smart: true, folders: folders,
                                                                       requireSameFile: true, now: .now),
                              file == item.previewFile else { continue }
                    case .mail:
                        guard let current = try? mail.retryCandidate(item.url, ignoring: rules, isRunning: isRunning),
                              current == item.tool else { continue }
                    case .advanced:
                        guard let current = try? advanced.retryCandidate(item.url, isRunning: isRunning),
                              current == item.tool else { continue }
                    default: continue
                    }
                    picks[item.url] = item.bytes
                }
            }
        }
        try Task.checkCancellation()
        guard try scanner.careDraftFile.read().stamp == stamp else { throw SupportFile.Failure.stale }
        var notes = ["Rechecked \(count) saved choices. Kept \(picks.count) for review."]
        if excluded > 0 { notes.append("Ignored paths or keepers · \(excluded).") }
        if changed > 0 { notes.append("Changed items, parents or keepers · \(changed).") }
        let missing = count - excluded - changed - matches.count
        if missing > 0 { notes.append("Missing or outside the current results · \(missing).") }
        if picks.count < matches.count { notes.append("Busy or no longer eligible · \(matches.count - picks.count).") }
        return Review(picks: picks, notice: notes.joined(separator: " "))
    }
}

extension Scanner {
    fileprivate var careDraftFile: SupportFile { .init(home: home, filename: "CareDraft.json") }

    fileprivate func readCareDraft(now: Date) throws -> CareDraft? {
        let (stamp, data) = try careDraftFile.read()
        guard let stamp else { return nil }
        guard let data, let record = try? JSONDecoder().decode(CareDraft.Record.self, from: data),
              record.valid(in: home) else { throw SupportFile.Failure.storage }
        guard (0..<604_800).contains(now.timeIntervalSince(record.date)) else {
            try careDraftFile.forget(stamp)
            return nil
        }
        return CareDraft(record: record, stamp: stamp)
    }

    public func careDraft(now: Date = .now) async throws -> CareDraft? {
        try readCareDraft(now: now)
    }

    public func forgetCareDraft(_ draft: CareDraft) async throws {
        try careDraftFile.forget(draft.stamp)
    }

    public func forgetDamagedCareDraft() async throws {
        let (stamp, data) = try careDraftFile.read()
        guard let stamp else { return }
        if let data, let record = try? JSONDecoder().decode(CareDraft.Record.self, from: data),
           record.valid(in: home) { throw SupportFile.Failure.stale }
        try careDraftFile.forget(stamp)
    }

    public func saveCareDraft(sections: [SmartCleanup.Section], picks: [URL: Int64], options: CareOptions,
                              position: CareDraft.Position, replacing draft: CareDraft? = nil,
                              now: Date = .now) async throws -> CareDraft {
        guard picks.count <= BulkCleanup.capacity else { throw SupportFile.Failure.tooLarge }
        var marks = [CareDraft.Mark]()
        let folders = options.isQuick ? [] : options.fileFolders ?? [downloadsRoot]
        for section in sections {
            guard section.home == home else { throw CareRetryError.settingsChanged }
            for item in section.items {
                try Task.checkCancellation()
                guard picks[item.url] == item.bytes else { continue }
                guard !ignored.overlaps(item.url),
                      item.keeper.map({ picks[$0.url] == nil && !ignored.overlaps($0.url) }) != false else {
                    throw SpaceInventory.Failure.selection
                }
                marks.append(try CareDraft.Mark(item, in: section, folders: folders))
            }
        }
        let record = CareDraft.Record(id: UUID(), date: now, quick: options.isQuick, position: position, marks: marks)
        guard marks.count == picks.count, record.valid(in: home) else { throw SpaceInventory.Failure.selection }
        let stamp = try careDraftFile.write(JSONEncoder().encode(record), replacing: draft?.stamp)
        return CareDraft(record: record, stamp: stamp)
    }
}
