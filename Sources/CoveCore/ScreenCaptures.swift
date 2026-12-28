import Darwin
import Foundation

/// A transient filter over the user's regular file review. No media or thumbnails are decoded.
public struct ScreenCaptures: Sendable {
    public enum Category: String, CaseIterable, Sendable {
        case all = "All captures"
        case screenshots = "Screenshots"
        case large = "Recordings ≥ 100 MB"
        case smaller = "Recordings < 100 MB"

        static func recording(allocated: Int64) -> Self {
            allocated >= FileQuery.Filter.large.minimumBytes ? .large : .smaller
        }
    }

    public enum Evidence: String, Sendable {
        case tag = "Capture tag"
        case filename = "Name match"
    }

    private var matches = [FileItem: (category: Category, evidence: Evidence)]()
    public private(set) var skipped = 0

    public func evidence(for file: FileItem) -> Evidence? { matches[file]?.evidence }

    public static func identify(in report: Report) async throws -> Self {
        var result = Self()
        guard case .files = report.scope else { return result }
        for file in report.files {
            try Task.checkCancellation()
            let video: Bool
            switch file.url.pathExtension.lowercased() {
            case "png", "jpg", "jpeg", "tiff", "tif", "heic", "heif", "gif", "webp", "pdf": video = false
            case "mov", "mp4", "m4v", "webm", "mkv": video = true
            default: continue
            }
            guard Downloads.isComplete(file) else { result.skipped += 1; continue }
            do {
                let evidence = try Duplicates.withFile(file) { handle, _ -> Evidence? in
                    var buffer = [UInt8](repeating: 0, count: 512)
                    let size = fgetxattr(handle.fileDescriptor, "com.apple.metadata:kMDItemIsScreenCapture",
                                         &buffer, buffer.count, 0, 0)
                    if size >= 0 {
                        let tag = try PropertyListSerialization.propertyList(from: Data(buffer.prefix(size)), format: nil)
                        return (tag as? NSNumber) == 1 || (tag as? String) == "1" ? .tag : nil
                    }
                    guard errno == ENOATTR || errno == ENOTSUP else { throw CocoaError(.fileReadUnknown) }
                    let name = file.url.deletingPathExtension().lastPathComponent.lowercased()
                    let probable = video ? name.contains(/^screen[ _-]?recording[ _-]+[0-9]/)
                                         : name.contains(/^screen[ _-]?shot[ _-]+[0-9]/)
                    return probable ? .filename : nil
                }
                if let evidence {
                    let category: Category = video ? .recording(allocated: file.allocated) : .screenshots
                    result.matches[file] = (category, evidence)
                }
            } catch is CancellationError { throw CancellationError() }
            catch { result.skipped += 1 }
        }
        try Task.checkCancellation()
        return result
    }

    public func groups(in report: Report, query: FileQuery, modified: ClosedRange<Date>?,
                       calendar: Calendar = .current) async -> [Category: FileQuery.Batch] {
        guard case .files = report.scope else { return [:] }
        var captures = report
        captures.files = []
        let first = modified.map { calendar.startOfDay(for: $0.lowerBound) }
        let end = modified.flatMap { calendar.dateInterval(of: .day, for: $0.upperBound)?.end }
        for file in report.files {
            if Task.isCancelled { return [:] }
            guard matches[file] != nil else { continue }
            if let first, file.modified < first || file.modified >= (end ?? first) { continue }
            captures.files.append(file)
        }
        var filter = query
        filter.filter = .all
        return filter.grouped(await filter.results(in: captures), all: Category.all) { matches[$0]!.category }
    }
}
