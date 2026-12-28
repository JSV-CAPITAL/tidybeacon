import Darwin
import Foundation

public enum Downloads {
    public enum Source: Hashable, Sendable {
        case all, unknown, app(String)

        public var title: String {
            switch self {
            case .all: "All apps"
            case .unknown: "Unknown app"
            case .app(let name): name
            }
        }

        // This untrusted label is for grouping only. Never use it to identify or launch an app.
        static func reported(by data: ArraySlice<UInt8>) -> Self {
            let fields = data.split(separator: 59, omittingEmptySubsequences: false)
            guard (3...4).contains(fields.count), (1...8).contains(fields[0].count),
                  (1...16).contains(fields[1].count),
                  fields.prefix(2).allSatisfy({ $0.allSatisfy { Unicode.Scalar($0).properties.isASCIIHexDigit } }),
                  let raw = String(bytes: fields[2], encoding: .utf8) else { return .unknown }
            guard let name = appLabel(raw),
                  ![Self.unknown.title, Self.all.title].contains(where: { name.caseInsensitiveCompare($0) == .orderedSame })
            else { return .unknown }
            return .app(name)
        }

        static func appLabel(_ raw: String) -> String? {
            guard raw.utf8.count <= 512 else { return nil }
            let name = raw.trimmingCharacters(in: .whitespaces)
            let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: " ._+()-"))
            guard (1...80).contains(name.utf8.count), name.unicodeScalars.allSatisfy(allowed.contains),
                  name.rangeOfCharacter(from: .letters) != nil else { return nil }
            return name
        }
    }

    public static func sources(in report: Report) async throws -> [URL: Source] {
        guard report.scope == .downloads else { return [:] }
        var result = [URL: Source]()
        var data = [UInt8](repeating: 0, count: 512)
        for file in report.files {
            try Task.checkCancellation()
            result[file.url] = source(of: file, buffer: &data)
        }
        try Task.checkCancellation()
        return result
    }

    // Read only the local quarantine tag. No URLs, browsing history or launch services database.
    static func source(of file: FileItem, buffer: inout [UInt8]) -> Source? {
        try? Duplicates.withFile(file) { handle, _ -> Source in
            let count = fgetxattr(handle.fileDescriptor, "com.apple.quarantine", &buffer, buffer.count, 0, 0)
            guard count > 0 else { return .unknown }
            return Source.reported(by: buffer.prefix(count))
        }
    }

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
        !hasPartialComponent(file.url.deletingLastPathComponent()) && completeLeaf(file)
    }

    static func hasPartialComponent(_ directory: URL) -> Bool {
        directory.pathComponents.contains { partial.contains(($0 as NSString).pathExtension.lowercased()) }
    }

    // A walk can check the shared parent once. Revalidation always checks the full path.
    static func completeLeaf(_ file: FileItem) -> Bool {
        guard !partial.contains((file.url.lastPathComponent as NSString).pathExtension.lowercased()) else { return false }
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
        return grouped(files, all: Downloads.Category.all, key: Downloads.category(of:))
    }

    func groupedByApp(in report: Report, sources: [URL: Downloads.Source]) async -> [Downloads.Source: Batch] {
        guard report.scope == .downloads else { return [:] }
        return grouped(await results(in: report), all: Downloads.Source.all) { file in
            guard case .app(let name) = sources[file.url] else { return .unknown }
            return .app(name)
        }
    }

    internal func grouped<Key: Hashable>(_ files: [FileItem], all: Key, key: (FileItem) -> Key) -> [Key: Batch] {
        var groups = [all: Batch(files: files)]
        for file in files {
            if Task.isCancelled { return [:] }
            groups[all]?.total += file.allocated
            let type = key(file)
            groups[type, default: Batch()].files.append(file)
            groups[type]?.total += file.allocated
        }
        return groups
    }
}
