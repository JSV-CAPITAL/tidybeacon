import Foundation

/// In-memory only. Counts separate skipped files from protected groups.
public struct DuplicateCoverage: Sendable {
    public internal(set) var inventorySkips = 0
    public private(set) var counts = [Duplicates.Issue: Int]()
    public private(set) var examples = [Duplicates.Issue: URL]()
    public internal(set) var rechecked: Int?
    var requestedRoots = [URL]()

    var unreadable = Set<FileItem>()
    var retrySizes = Set<Int64>()
    var inventory = [FileItem]()
    var rules = IgnoreList()

    mutating func clearExamples() {
        examples = [:]
        inventory = []
    }

    mutating func record(_ file: FileItem, _ issue: Duplicates.Issue) {
        counts[issue, default: 0] += 1
        if examples[issue] == nil { examples[issue] = file.url }
        if issue != .metadata { unreadable.insert(file) }
        retrySizes.insert(file.size)
    }

    public var details: [String] {
        Duplicates.Issue.allCases.compactMap { reason in
            guard let count = counts[reason] else { return nil }
            return "\(reason.rawValue) · \(count.formatted()). \(reason.guidance)"
        }
    }
}

extension Report {
    // Only skip work for previously ruled-out files. Rebuild every actual group from disk,
    // including the keeper and all possible peers, even if it wasn't part of the failure.
    func comparisonCandidates(_ files: [FileItem], previous: Report?, ignoring rules: IgnoreList) throws -> [FileItem]? {
        guard let previous, let coverage = previous.duplicateCoverage,
              previous.home == home, previous.scope == scope, !previous.targetedRescan,
              coverage.inventorySkips == 0, skipped == 0, !coverage.retrySizes.isEmpty,
              coverage.rules == rules, coverage.inventory.count == files.count,
              folders.elementsEqual(previous.folders, by: { $0.url == $1.url && $0.stamp == $1.stamp })
        else { return nil }
        var remaining = Set<FileItem>()
        for item in coverage.inventory {
            try Task.checkCancellation()
            guard remaining.insert(item).inserted else { return nil }
        }
        let sizes = coverage.retrySizes.union(previous.groups.compactMap { $0.files.first?.size })
        var candidates = [FileItem]()
        for file in files {
            try Task.checkCancellation()
            guard remaining.remove(file) != nil else { return nil }
            if sizes.contains(file.size) { candidates.append(file) }
        }
        return candidates
    }

    public func retainedDuplicatePicks(_ picks: [URL: Int64], from prior: Report) -> [URL: Int64] {
        guard case .duplicates = scope, scope == prior.scope, home == prior.home, !picks.isEmpty,
              let before = TrashPlan(report: prior, selection: Set(picks.keys)) else { return [:] }
        var kept = [URL: Int64]()
        let files = Set(before.files)
        for group in groups where group.copyProtection == nil {
            guard let keeper = group.files.first(where: { picks[$0.url] == nil }) else { continue }
            for file in group.files where files.contains(file) && picks[file.url] == file.allocated &&
                before.keepers[file.url] == keeper {
                kept[file.url] = file.allocated
            }
        }
        guard let plan = TrashPlan(report: self, selection: Set(kept.keys)),
              plan.keepers.allSatisfy({ before.keepers[$0.key] == $0.value }) else { return [:] }
        return kept
    }
}
