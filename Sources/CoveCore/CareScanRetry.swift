import Foundation

public extension CareTool {
    /// Related checks share an inventory. A new folder inventory also changes
    /// whether Advanced Cleanup may include unfinished files in Downloads.
    var retryGroup: Set<CareTool> {
        switch self {
        case .startup, .agents: [.startup, .agents]
        case .files, .duplicates, .similar: [.files, .duplicates, .similar, .advanced]
        default: [self]
        }
    }
}

enum CareRetryError: LocalizedError {
    case settingsChanged
    case disabled
    case empty

    var errorDescription: String? {
        switch self {
        case .settingsChanged: "Scan settings changed. Start a new Smart Scan."
        case .empty: "Choose at least one check in Scan Options for this scan."
        case .disabled: "This check was off. Enable it and start a new Smart Scan."
        }
    }
}

extension CareReport {
    func validateRetry(_ tool: CareTool, options: CareOptions, home: URL, ignored: IgnoreList, usedBrew: Bool) throws {
        guard self.options == options, smart.cleanup.home == home, self.ignored == ignored,
              tool != .updates || self.usedBrew == usedBrew else { throw CareRetryError.settingsChanged }
        guard checks.contains(where: { $0.id == tool && $0.status != .off }) else { throw CareRetryError.disabled }
    }

    /// Carry review decisions across retries only when both the selected item
    /// and the copy being kept still match. Moves independently check the disk.
    public func retainedPicks(_ picks: [URL: Int64], from previous: CareReport) -> [URL: Int64] {
        guard !picks.isEmpty, date == previous.date, options == previous.options, ignored == previous.ignored,
              smart.cleanup.home == previous.smart.cleanup.home else { return [:] }
        return matchingPicks(picks, from: previous.cleanup.sections)
    }

    /// Match the final inventory, then recheck each original choice and its keeper on disk.
    public func retainedPreviewPicks(_ picks: [URL: Int64], from sections: [SmartCleanup.Section],
                                     browsers: BrowserStorage, xcodeIsBusy: () -> Bool = XcodeStorage.isBusy,
                                     isRunning: (String) -> Bool) throws -> [URL: Int64] {
        guard !picks.isEmpty, !options.isQuick, sections.allSatisfy({ $0.home == smart.cleanup.home }) else { return [:] }
        let matches = matchingPicks(picks, from: sections)
        guard let plan = cleanup.plan(selecting: Set(matches.keys)), !plan.conflicts(with: ignored) else { return [:] }
        return try Self.recheckPreview(matches, sections: plan.sections, home: smart.cleanup.home,
                                       ignored: ignored, browsers: browsers, xcodeIsBusy: xcodeIsBusy, isRunning: isRunning)
    }

    public static func recheckPreview(_ picks: [URL: Int64], sections: [SmartCleanup.Section], home: URL,
                                      ignored: IgnoreList, browsers: BrowserStorage,
                                      xcodeIsBusy: () -> Bool = XcodeStorage.isBusy,
                                      isRunning: (String) -> Bool) throws -> [URL: Int64] {
        guard !picks.isEmpty else { return [:] }
        let scanner = Scanner(home: home)
        var result = [URL: Int64]()
        var buildsIdle: Bool?
        for section in sections where section.home == home {
            try Task.checkCancellation()
            if section.id == .xcode {
                guard section.items.contains(where: { picks[$0.url] != nil }) else { continue }
                if buildsIdle == nil { buildsIdle = !xcodeIsBusy() }
                guard buildsIdle == true else { continue }
            }
            for entry in section.items where picks[entry.url] == entry.bytes && !ignored.overlaps(entry.url) {
                try Task.checkCancellation()
                switch section.id {
                case .caches, .logs, .installers:
                    let kind: Kind = section.id == .installers ? .installers : section.id == .caches ? .caches : .logs
                    guard let file = entry.previewFile, file == FileItem.capture(entry.url), kind.accepts(file, at: .now),
                          kind != .installers || (file.url.deletingLastPathComponent() == scanner.downloadsRoot && Downloads.isComplete(file)),
                          scanner.permitsMove(from: entry.url.deletingLastPathComponent(), scope: .cleanup) else { continue }
                case .copies, .personalCopies:
                    func eligible(_ file: FileItem) -> Bool {
                        let parent = file.url.deletingLastPathComponent()
                        guard !ignored.overlaps(file.url),
                              let root = section.copyRoots.first(where: { parent.pathComponents.starts(with: $0.url.pathComponents) }),
                              let info = directoryInfo(root.url), TrashRecovery.sameObject(root.stamp, info) else { return false }
                        return scanner.permitsMove(from: parent, scope: .duplicates(root.url)) && Downloads.isComplete(file)
                    }
                    // A download marker can appear during a long comparison without touching either file.
                    guard let file = entry.previewFile, let keeper = entry.keeper, picks[keeper.url] == nil,
                          eligible(file), eligible(keeper), try Duplicates.identical(file, keeper),
                          eligible(file), eligible(keeper) else { continue }
                case .browser, .xcode:
                    do {
                        let candidate = section.id == .browser
                            ? try browsers.retryCandidate(entry.url, isRunning: isRunning)
                            : try XcodeStorage(home: home).retryCandidate(entry.url, now: .now)
                        guard let tool = entry.tool, candidate == tool else { continue }
                    } catch is CancellationError { throw CancellationError() }
                    catch { continue }
                default: continue
                }
                result[entry.url] = entry.bytes
            }
        }
        // A build starting during a later page invalidates the entire Xcode selection.
        if buildsIdle == true && xcodeIsBusy() {
            for section in sections where section.id == .xcode {
                for item in section.items { result[item.url] = nil }
            }
        }
        try Task.checkCancellation()
        return result
    }

    private func matchingPicks(_ picks: [URL: Int64], from sections: [SmartCleanup.Section]) -> [URL: Int64] {
        var prior = [URL: (SmartCleanup.Category, SmartCleanup.Entry)]()
        for section in sections {
            for item in section.items where picks[item.url] == item.bytes {
                prior[item.url] = (section.id, item)
            }
        }
        var retained = [URL: Int64]()
        for section in cleanup.sections {
            for item in section.items {
                guard let (category, old) = prior[item.url], category == section.id,
                      old.bytes == item.bytes, old.advancedKind == item.advancedKind, old.tool == item.tool,
                      old.previewFile == item.previewFile, old.keeper == item.keeper else { continue }
                if let keeper = item.keeper, picks[keeper.url] != nil { continue }
                retained[item.url] = item.bytes
            }
        }
        return retained
    }
}
