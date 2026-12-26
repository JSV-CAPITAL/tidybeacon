import Darwin
import Foundation

public enum Downloads {
    public enum Category: String, CaseIterable, Sendable {
        case all = "All"
        case installers = "Installers"
        case archives = "Archives"
        case documents = "Documents"
        case images = "Images"
        case media = "Media"
        case other = "Other"
    }

    static func category(of file: FileItem) -> Category {
        switch file.url.pathExtension.lowercased() {
        case "dmg", "pkg", "mpkg", "msi": .installers
        case "zip", "tar", "gz", "tgz", "bz2", "xz", "zst", "7z", "rar", "xip": .archives
        case "pdf", "doc", "docx", "xls", "xlsx", "ppt", "pptx", "odt", "ods", "odp", "pages",
             "key", "numbers", "txt", "md", "rtf", "csv", "epub": .documents
        case "jpg", "jpeg", "png", "gif", "tif", "tiff", "webp", "heic", "heif", "avif", "svg",
             "bmp", "dng", "raw", "psd": .images
        case "mp4", "m4v", "mov", "avi", "mkv", "webm", "mpeg", "mp3", "aac", "m4a", "wav",
             "aiff", "flac", "ogg", "opus": .media
        default: .other
        }
    }

    private static let partial: Set<String> = [
        "download", "crdownload", "opdownload", "part", "partial", "filepart", "tmp", "temp",
        "incomplete", "aria2", "!qb", "!ut"
    ]

    public static func isComplete(_ file: FileItem) -> Bool {
        for name in file.url.pathComponents.reversed() {
            if partial.contains((name as NSString).pathExtension.lowercased()) { return false }
        }
        // aria2 can preallocate the final filename while the download is still in progress.
        return metadata(file.url.appendingPathExtension("aria2")) == nil && errno == ENOENT
    }
}

public extension FileQuery {
    struct Batch: Sendable {
        public fileprivate(set) var files: [FileItem] = []
        public fileprivate(set) var total: Int64 = 0

        public func selectedCount(in picks: [URL: Int64]) -> Int {
            picks.isEmpty ? 0 : files.reduce(0) { $0 + (picks[$1.url] == nil ? 0 : 1) }
        }

        public func setSelected(_ selected: Bool, in picks: inout [URL: Int64]) {
            for file in files { picks[file.url] = selected ? file.allocated : nil }
        }
    }

    func grouped(in report: Report, lastUse: [URL: Date]? = nil) async -> [Downloads.Category: Batch] {
        let files = await results(in: report, lastUse: lastUse)
        var groups: [Downloads.Category: Batch] = [.all: Batch(files: files)]
        for file in files {
            if Task.isCancelled { return [:] }
            groups[.all]?.total += file.allocated
            let type = Downloads.category(of: file)
            groups[type, default: Batch()].files.append(file)
            groups[type]?.total += file.allocated
        }
        return groups
    }
}
