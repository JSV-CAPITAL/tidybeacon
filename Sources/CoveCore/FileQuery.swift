import Foundation

public struct FileQuery: Equatable, Sendable {
    public enum Filter: String, CaseIterable, Sendable {
        case candidates = "Large or old"
        case large = "100 MB or more"
        case huge = "1 GB or more"
        case old = "90 days or older"
        case year = "365 days or older"
        case all = "All files"

        public func includes(_ file: FileItem, on date: Date) -> Bool {
            let days = date.timeIntervalSince(file.modified) / 86_400
            switch self {
            case .candidates: return file.allocated >= 100_000_000 || days >= 90
            case .large: return file.allocated >= 100_000_000
            case .huge: return file.allocated >= 1_000_000_000
            case .old: return days >= 90
            case .year: return days >= 365
            case .all: return true
            }
        }
    }

    public enum Order: String, CaseIterable, Sendable {
        case largest = "Largest first"
        case oldest = "Oldest first"
        case newest = "Newest first"
    }

    public var filter: Filter = .candidates
    public var order: Order = .largest
    public var search = ""
    public init() {}

    public func results(in report: Report) async -> [FileItem] {
        let text = search.trimmingCharacters(in: .whitespacesAndNewlines)
        var visible: [FileItem] = []
        for file in report.files {
            if Task.isCancelled { return [] }
            guard filter.includes(file, on: report.date) else { continue }
            if text.isEmpty || file.url.path.localizedCaseInsensitiveContains(text) {
                visible.append(file)
            }
        }
        switch order {
        case .largest: break // Scanner already sorts by allocated size.
        case .oldest: visible.sort { $0.modified < $1.modified }
        case .newest: visible.sort { $0.modified > $1.modified }
        }
        return visible
    }
}
