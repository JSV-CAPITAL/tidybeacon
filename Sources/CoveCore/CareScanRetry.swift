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

    var errorDescription: String? {
        switch self {
        case .settingsChanged: "Scan settings changed. Start a new Smart Scan."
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
        var prior = [URL: (SmartCleanup.Category, SmartCleanup.Entry)]()
        for section in previous.cleanup.sections {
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
