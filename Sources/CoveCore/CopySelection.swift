import Foundation

public enum CopySelection: Sendable {
    case oldest, newest

    public func keeper(in group: Group) -> FileItem? {
        guard group.kind == .copies, group.files.count > 1 else { return nil }
        return group.files.min { a, b in
            if a.modified == b.modified { return a.url.path < b.url.path }
            return self == .oldest ? a.modified < b.modified : a.modified > b.modified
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
        guard group.kind == .copies, group.files.count > 1, group.files.contains(kept) else { return }
        for file in group.files {
            selection[file.url] = file.url == kept.url ? nil : file.allocated
        }
    }
}
