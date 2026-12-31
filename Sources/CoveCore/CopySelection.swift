import Foundation

public enum CopySelection: Sendable, Equatable, Codable {
    case oldest, newest
    case preferred(URL)

    private func isPreferred(_ file: FileItem) -> Bool {
        guard case .preferred(let folder) = self else { return false }
        return file.url.deletingLastPathComponent().pathComponents.starts(with: folder.pathComponents)
    }

    public func reason(for keeper: FileItem) -> String {
        switch self {
        case .oldest: "Oldest modification"
        case .newest: "Newest modification"
        case .preferred: isPreferred(keeper) ? "Preferred folder · oldest there" : "Outside preferred folder · oldest"
        }
    }

    public func keeper(in group: Group) -> FileItem? {
        guard group.kind == .copies, group.copyProtection == nil, group.files.count > 1 else { return nil }
        if let fixed = group.splitKeeper { return group.files.first { $0.url == fixed } }
        return group.files.min { a, b in
            let left = isPreferred(a), right = isPreferred(b)
            if left != right { return left }
            if a.modified == b.modified { return a.url.path < b.url.path }
            return self == .newest ? a.modified > b.modified : a.modified < b.modified
        }
    }

    public func savings(in group: Group) -> Int64 {
        guard let kept = keeper(in: group) else { return 0 }
        return group.bytes - kept.allocated
    }

    public func select(in groups: [Group], addingTo selection: [URL: Int64]) -> [URL: Int64] {
        var result = selection
        for group in groups {
            guard group.files.allSatisfy({ result[$0.url] == nil }), let kept = keeper(in: group) else { continue }
            Self.keepOnly(kept, in: group, selection: &result)
        }
        return result
    }

    public static func keepOnly(_ kept: FileItem, in group: Group, selection: inout [URL: Int64]) {
        guard group.kind == .copies, group.copyProtection == nil, group.files.count > 1, group.files.contains(kept) else { return }
        guard group.splitKeeper == nil || group.splitKeeper == kept.url else { return }
        for file in group.files {
            selection[file.url] = file.url == kept.url ? nil : file.allocated
        }
    }
}
