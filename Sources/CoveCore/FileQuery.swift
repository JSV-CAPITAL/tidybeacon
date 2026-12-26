import CoreServices
import Foundation

func spotlightLastUse(_ url: URL) -> Date? {
    // Spotlight can give never-opened files a last-used date equal to their creation date.
    let keys = [kMDItemLastUsedDate as String, "kMDItemUseCount", "kMDItemUsedDates"]
    guard let item = MDItemCreateWithURL(nil, url as CFURL),
          let info = MDItemCopyAttributes(item, keys as CFArray) as? [String: Any],
          (info["kMDItemUseCount"] as? Int ?? 0) > 0 || (info["kMDItemUsedDates"] as? [Date])?.isEmpty == false
    else { return nil }
    return info[kMDItemLastUsedDate as String] as? Date
}

public struct FileQuery: Equatable, Sendable {
    public struct Filter: Hashable, Sendable {
        public var minimumBytes: Int64 = 0
        public var minimumDays: Int = 0
        public var requireBoth = false

        public static let candidates = Self(minimumBytes: 100_000_000, minimumDays: 90)
        public static let large = Self(minimumBytes: 100_000_000)
        public static let huge = Self(minimumBytes: 1_000_000_000)
        public static let old = Self(minimumDays: 90)
        public static let year = Self(minimumDays: 365)
        public static let all = Self()

        public func includes(_ file: FileItem, on date: Date) -> Bool {
            includes(file, timestamp: file.modified, on: date)
        }

        func includes(_ file: FileItem, timestamp: Date?, on date: Date) -> Bool {
            let large = file.allocated >= minimumBytes
            if minimumDays == 0 { return large }
            let old = timestamp.map { date.timeIntervalSince($0) >= Double(minimumDays) * 86_400 } ?? false
            if minimumBytes == 0 { return old }
            return requireBoth ? large && old : large || old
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

    public static func lastUseDates(in report: Report) async throws -> [URL: Date] {
        try lastUseDates(in: report, read: spotlightLastUse)
    }

    static func lastUseDates(in report: Report, read: (URL) -> Date?) throws -> [URL: Date] {
        var dates = [URL: Date]()
        for file in report.files {
            try Task.checkCancellation()
            guard file.isCurrent(), let date = autoreleasepool(invoking: { read(file.url) }),
                  date.timeIntervalSince1970 > 0, date <= .now else { continue }
            dates[file.url] = date
        }
        try Task.checkCancellation()
        return dates
    }

    public func results(in report: Report, lastUse: [URL: Date]? = nil) async -> [FileItem] {
        // A missing Spotlight record is never evidence of inactivity.
        func timestamp(_ file: FileItem) -> Date? {
            if let lastUse { return lastUse[file.url] }
            return file.modified
        }
        let text = search.trimmingCharacters(in: .whitespacesAndNewlines)
        var visible: [FileItem] = []
        for file in report.files {
            if Task.isCancelled { return [] }
            guard filter.includes(file, timestamp: timestamp(file), on: report.date) else { continue }
            if text.isEmpty || file.url.path.localizedCaseInsensitiveContains(text) {
                visible.append(file)
            }
        }
        switch order {
        case .largest: break // Scanner already sorts by allocated size.
        case .oldest: visible.sort { (timestamp($0) ?? .distantFuture) < (timestamp($1) ?? .distantFuture) }
        case .newest: visible.sort { (timestamp($0) ?? .distantPast) > (timestamp($1) ?? .distantPast) }
        }
        return visible
    }
}
